// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

contract GenericFeeManager is Initializable, UUPSUpgradeable {
    address public owner;

    // Asset-specific max annual fee (token => fee), 1e18 precision
    mapping(address => uint256) public maxAnnualFee;
    // Default max annual fee if asset not set (e.g., 25% = 0.25 * 1e18)
    uint256 public defaultMaxAnnualFee;

    event MaxAnnualFeeSet(address indexed asset, uint256 fee);

    function initialize(uint256 _defaultMaxAnnualFee) public initializer {
        owner = msg.sender;
        defaultMaxAnnualFee = _defaultMaxAnnualFee;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    // Set or update max annual fee for a specific asset
    function setMaxAnnualFee(address asset, uint256 fee) external onlyOwner {
        require(fee > 0 && fee <= 1e18, "Invalid fee");
        maxAnnualFee[asset] = fee;
        emit MaxAnnualFeeSet(asset, fee);
    }

    // Set the default max annual fee
    function setDefaultMaxAnnualFee(uint256 fee) external onlyOwner {
        require(fee > 0 && fee <= 1e18, "Invalid fee");
        defaultMaxAnnualFee = fee;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Zero address");
        owner = newOwner;
    }

    /**
     * @notice Calculates the fee rate for a given asset and parameters.
     * @param asset The address of the covered asset/token.
     * @param totalCoverageInAUSD Coverage to be provided (in AUSD, 1e18).
     * @param ausdLiquidity Total liquidity (in AUSD, 1e18).
     * @param expirationPeriod Coverage duration (in seconds).
     * @param lockPeriod Lock duration (in seconds).
     * @return feeRate The fee rate (in 1e18 precision).
     */
    function calculateFeeRate(
        address asset,
        uint256 totalCoverageInAUSD,
        uint256 ausdLiquidity,
        uint256 expirationPeriod,
        uint256 lockPeriod
    ) external view returns (uint256 feeRate) {
        require(ausdLiquidity > 0, "AUSD Liquidity must be > 0");

        uint256 ratio = (totalCoverageInAUSD * 1e18) / ausdLiquidity;
        uint256 expirationDays = expirationPeriod / 86400;
        if (expirationDays > 365) {
            expirationDays = 365;
        }

        uint256 fraction = (expirationDays * 1e18) / 365;
        uint256 sqrtFraction = Math.sqrt(fraction);

        uint256 minFee = 5000000000000000; // 0.5%
        uint256 maxFee = maxAnnualFee[asset] > 0 ? maxAnnualFee[asset] : defaultMaxAnnualFee;
        uint256 initialFee = (ratio * maxFee * sqrtFraction) / 1e27;

        if (initialFee < minFee) {
            initialFee = minFee;
        }

        if (expirationPeriod > 0) {
            uint256 coverageFraction = (lockPeriod * 1e18) / expirationPeriod;
            uint256 discount = _calculateLockDiscount(coverageFraction);
            if (discount > 0) {
                initialFee = (initialFee * (1e18 - discount)) / 1e18;
            }
        }

        if (initialFee < minFee) {
            initialFee = minFee;
        }

        feeRate = initialFee;
    }

    function _calculateLockDiscount(uint256 coverageFraction) internal pure returns (uint256 discount) {
        if (coverageFraction >= 900000000000000000) {
            discount = 700000000000000000;
        } else if (coverageFraction >= 800000000000000000) {
            discount = 600000000000000000;
        } else if (coverageFraction >= 700000000000000000) {
            discount = 500000000000000000;
        } else if (coverageFraction >= 600000000000000000) {
            discount = 400000000000000000;
        } else if (coverageFraction >= 500000000000000000) {
            discount = 300000000000000000;
        } else if (coverageFraction >= 400000000000000000) {
            discount = 200000000000000000;
        } else if (coverageFraction >= 300000000000000000) {
            discount = 100000000000000000;
        } else {
            discount = 0;
        }
    }
}
