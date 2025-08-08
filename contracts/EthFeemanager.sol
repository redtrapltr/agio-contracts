// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

contract FeeManager is Initializable, UUPSUpgradeable {
    address public owner;
    // For Ethereum coverage, set maximum annual fee to 25% (0.25 * 1e18)
    uint256 public maxAnnualFee;

    /**
     * @dev Initialize the upgradeable contract. Replaces the constructor.
     */
    function initialize() public initializer {
        owner = msg.sender;
        maxAnnualFee = 250000000000000000; // 25% fee with 1e18 precision
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    /**
     * @notice Calculates the fee rate based on input parameters.
     * Fee Calculation Steps:
     * 1. ratio = totalCoverageInAUSD / ausdLiquidity (scaled in 1e18)
     * 2. expirationDays = expirationPeriod / 86400, capped at 365 days.
     * 3. fraction = (expirationDays * 1e18) / 365.
     *    sqrtFraction = sqrt(fraction) (if fraction==1e18 then sqrtFraction==1e9).
     * 4. feeBase = (ratio * maxAnnualFee * sqrtFraction) / 1e27.
     * 5. Enforce minimum fee = 0.5% = 0.005 * 1e18.
     * 6. coverageFraction = lockPeriod / expirationPeriod (scaled in 1e18).
     * 7. Apply a lock discount based on coverageFraction.
     * 8. Enforce minimum fee again.
     *
     * Returns final fee rate in 1e18 precision.
     */
    function calculateFeeRate(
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
        uint256 initialFee = (ratio * maxAnnualFee * sqrtFraction) / 1e27;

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

    function setMaxAnnualFee(uint256 _maxAnnualFee) external onlyOwner {
        require(_maxAnnualFee > 0 && _maxAnnualFee <= 1e18, "Invalid fee");
        maxAnnualFee = _maxAnnualFee;
    }

    function transferOwnership(address newOwner) external onlyOwner {
    require(newOwner != address(0), "New owner cannot be zero address");
    owner = newOwner;
}

}
