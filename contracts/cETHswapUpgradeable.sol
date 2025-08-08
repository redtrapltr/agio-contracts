// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC721/extensions/ERC721EnumerableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/CountersUpgradeable.sol";




/**
 * @dev Interface for the Chainlink-based ETH price oracle.
 */
interface IEthPriceOracle {
    function getPrice() external view returns (uint256);
}

interface IFeeManager {
    function calculateFeeRate(
        uint256 totalEthCoveredInAUSD,
        uint256 ausdLiquidity,
        uint256 expirationPeriod,
        uint256 lockPeriod
    ) external view returns (uint256 feeRate);
}

interface IcEthToken is IERC20 {
    function mint(address account, uint256 amount) external;
    function burn(address account, uint256 amount) external;
}

/**
 * @dev Interface for a staking contract that distributes rewards in ETH.
 */
interface IAgioStaking {
    function distributeRewards(uint256 rewardAmountETH) external payable;
}

/**
 * @dev Interface for the ETH coverage pool.
 */
interface IEthCoveragePool {
    function getTotalLiquidity() external view returns (uint256);
    function payOutCoverage(address to, uint256 amountAUSD) external;
}

contract CEthSwap is Initializable, ERC721EnumerableUpgradeable, UUPSUpgradeable {
    using CountersUpgradeable for CountersUpgradeable.Counter;

    // Contract references
    IEthPriceOracle public ethPriceOracle;
    IFeeManager public feeManager;
    IcEthToken public cEthToken;
    IEthCoveragePool public coveragePool;
    IAgioStaking public stakingContract;
    address public owner;

    uint256 public maxTotalEthExchange; // maximum total ETH premium allowed
    uint256 public totalEthExchanged;   // total effective ETH premium exchanged so far

    // Fee distribution percentages (must sum to 100)
    uint256 public liquidityProviderFeePercent;
    uint256 public stakerFeePercent;

    // Maximum coverage ratio (e.g., 2e18 = 200%)
    uint256 public maxCoverageRatio;

    // Minimum lock and expiration times (in seconds)
    uint256 public minLockTime;
    uint256 public minExpirationTime;

    struct CoverageNFT {
        uint256 cEthAmount;       // 1 cETH = 1 ETH coverage
        uint256 lockedPrice;      // in AUSD (Chainlink price scaled to 18 decimals)
        uint256 mintTimestamp;
        uint256 expirationPeriod; // seconds
        uint256 lockPeriod;       // seconds
    }

    // Lock info for fee unlocking on redemption (fees are in ETH)
    struct LockInfo {
        uint256 cEthAmount;
        uint256 lockTimestamp;
        uint256 lockDuration;
        uint256 remainingFee; // in ETH
    }

    struct SwapParams {
        uint256 lockPeriod;
        uint256 expirationPeriod;
    }

    mapping(uint256 => CoverageNFT) public coverageNFTs;
    mapping(address => LockInfo[]) public lockInfo;

    CountersUpgradeable.Counter private _tokenIdCounter;


    event FeeDistributed(uint256 feeAmountETH, uint256 liquidityShare, uint256 stakerShare);
    event CoverageNFTMinted(address indexed owner, uint256 indexed tokenId, uint256 cEthAmount, uint256 expirationPeriod);
    event SwapEthForCEth(
        address indexed user,
        uint256 ethPremium,
        uint256 cEthAmount,
        uint256 feeETH,
        uint256 lockPeriod,
        uint256 expirationPeriod
    );
    event RedeemCEthForEth(
        address indexed user,
        uint256 cEthAmount,
        uint256 ethAmountReceived,
        uint256 feeDeducted
    );
    event MinLockAndExpirationTimesUpdated(uint256 newMinLockTime, uint256 newMinExpirationTime);

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }

    /**
     * @dev Initialize the upgradeable contract. Replaces the constructor.
     */
    function initialize(
        address _ethPriceOracle,
        address _feeManager,
        address _stakingContract,
        address _cEthToken,
        address _coveragePool
    ) public initializer {
        __ERC721_init("CoverageNFT", "cNFT");
        __ERC721Enumerable_init();
        __UUPSUpgradeable_init();

        ethPriceOracle = IEthPriceOracle(_ethPriceOracle);
        feeManager = IFeeManager(_feeManager);
        stakingContract = IAgioStaking(_stakingContract);
        cEthToken = IcEthToken(_cEthToken);
        coveragePool = IEthCoveragePool(_coveragePool);
        owner = msg.sender;
        
        // Set initial values in the initializer:
        liquidityProviderFeePercent = 70;
        stakerFeePercent = 30;
        maxCoverageRatio = 2e18;
        minLockTime = 7 days;
        minExpirationTime = 7 days;
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    function setMaxTotalEthExchange(uint256 _maxTotalEthExchange) external onlyOwner {
        maxTotalEthExchange = _maxTotalEthExchange;
    }

    function setFeeDistribution(uint256 liquidityProviderPercent, uint256 stakerPercent) external onlyOwner {
        require(liquidityProviderPercent + stakerPercent == 100, "Sum must be 100");
        liquidityProviderFeePercent = liquidityProviderPercent;
        stakerFeePercent = stakerPercent;
    }

    function setMaxCoverageRatio(uint256 _maxCoverageRatio) external onlyOwner {
        require(_maxCoverageRatio > 0, "Invalid coverage ratio");
        maxCoverageRatio = _maxCoverageRatio;
    }

    function setMinLockAndExpirationTimes(uint256 _minLock, uint256 _minExpire) external onlyOwner {
        require(_minLock > 0, "Lock > 0");
        require(_minExpire >= _minLock, "Expire >= Lock");
        minLockTime = _minLock;
        minExpirationTime = _minExpire;
        emit MinLockAndExpirationTimesUpdated(_minLock, _minExpire);
    }

    /**
     * @notice Purchase coverage by sending ETH.
     * The ETH premium is converted to an AUSD equivalent (using the Chainlink price)
     * to calculate a fee (in AUSD, then converted back to ETH). The fee is split and distributed in ETH.
     * The net premium mints an equal amount of cETH.
     */
    function swapEthForCEth(SwapParams calldata params) external payable {
        require(msg.value > 0, "No ETH sent");
        _validateSwapParams(msg.value, params.lockPeriod, params.expirationPeriod);

        uint256 ethPrice = ethPriceOracle.getPrice(); // in AUSD with 18 decimals
        uint256 premiumInAUSD = (msg.value * ethPrice) / 1e18;

        uint256 totalCoveredAUSD = (cEthToken.totalSupply() * ethPrice) / 1e18;
        uint256 ausdLiquidity = coveragePool.getTotalLiquidity();
        uint256 feeRate = feeManager.calculateFeeRate(
            totalCoveredAUSD + premiumInAUSD,
            ausdLiquidity,
            params.expirationPeriod,
            params.lockPeriod
        );
        uint256 feeInAUSD = (premiumInAUSD * feeRate) / 1e18;
        uint256 feeInETH = (feeInAUSD * 1e18) / ethPrice;
        require(feeInETH < msg.value, "Fee >= premium?");

        uint256 effectiveEth = msg.value - feeInETH;
        totalEthExchanged += effectiveEth;

        cEthToken.mint(msg.sender, effectiveEth);

        // Lock the remaining half of the fee for potential later deduction (if applicable)
        uint256 halfFee = (feeInETH + 1) / 2;
        uint256 otherHalfFee = feeInETH - halfFee;

        lockInfo[msg.sender].push(
            LockInfo({
                cEthAmount: effectiveEth,
                lockTimestamp: block.timestamp,
                lockDuration: params.lockPeriod,
                remainingFee: otherHalfFee
            })
        );

        _distributeImmediateFees(halfFee);

        uint256 tokenId = _tokenIdCounter.current();
        _safeMint(msg.sender, tokenId);
        coverageNFTs[tokenId] = CoverageNFT({
            cEthAmount: effectiveEth,
            lockedPrice: ethPrice,
            mintTimestamp: block.timestamp,
            expirationPeriod: params.expirationPeriod,
            lockPeriod: params.lockPeriod
        });
        _tokenIdCounter.increment();

        // Emit event with local variables for clarity.
        uint256 lockPeriodLocal = params.lockPeriod;
        uint256 expirationPeriodLocal = params.expirationPeriod;
        emit SwapEthForCEth(msg.sender, msg.value, effectiveEth, feeInETH, lockPeriodLocal, expirationPeriodLocal);
    }

    // Distribute half the fee immediately to the coverage pool and staking contract.
    function _distributeImmediateFees(uint256 halfFee) internal {
        uint256 lpShare = (halfFee * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = halfFee - lpShare;

        if (lpShare > 0) {
            (bool sentLP, ) = payable(address(coveragePool)).call{value: lpShare}("");
            require(sentLP, "Pool fee transfer failed");
        }
        if (stakerShare > 0) {
            stakingContract.distributeRewards{value: stakerShare}(stakerShare);
        }
        emit FeeDistributed(halfFee, lpShare, stakerShare);
    }

    function _validateSwapParams(uint256 ethPremium, uint256 lockP, uint256 expP) internal view {
        require(ethPremium > 0, "premium > 0");
        require(lockP >= minLockTime, "Lock < minLock");
        require(expP >= minExpirationTime, "Expire < minExpire");
        require(lockP > 0 && lockP <= expP, "Bad lock/expire");
        require(expP <= 365 days, "Expire > 365d");
        require(totalEthExchanged + ethPremium <= maxTotalEthExchange, "Exceeds max premium");
        require(coveragePool.getTotalLiquidity() > 0, "No liquidity in pool");
        require(ethPriceOracle.getPrice() > 0, "ETH price = 0");

        uint256 ethPrice = ethPriceOracle.getPrice();
        uint256 currentCoverageAUSD = (cEthToken.totalSupply() * ethPrice) / 1e18;
        uint256 newCoverageAUSD = currentCoverageAUSD + ((ethPremium * ethPrice) / 1e18);
        require(
            (newCoverageAUSD * 1e18) / coveragePool.getTotalLiquidity() <= maxCoverageRatio,
            "Exceeds max coverage ratio"
        );
    }

    /**
     * @notice Redeem cETH to get back ETH premium, minus any fee still locked.
     */
    function redeemCEthForEth(uint256 cEthAmount) external {
        require(cEthToken.balanceOf(msg.sender) >= cEthAmount, "Insufficient cETH");
        uint256 unlockedCEth = getUnlockedCEthAmount(msg.sender);
        require(unlockedCEth >= cEthAmount, "Not enough unlocked cETH");

        cEthToken.burn(msg.sender, cEthAmount);

        uint256 totalFeeToDeduct = _processLockEntries(msg.sender, cEthAmount);
        uint256 effectiveEth = cEthAmount - totalFeeToDeduct;
        require(effectiveEth > 0, "Effective ETH = 0?");

        (bool sent, ) = payable(msg.sender).call{value: effectiveEth}("");
        require(sent, "ETH transfer failed");

        _distributeFees(totalFeeToDeduct);

        emit RedeemCEthForEth(msg.sender, cEthAmount, effectiveEth, totalFeeToDeduct);
    }

    // Distribute the final fee portion (using the same 70-30 split)
    function _distributeFees(uint256 feeAmount) internal {
        if (feeAmount == 0) return;
        uint256 lpShare = (feeAmount * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = feeAmount - lpShare;

        if (lpShare > 0) {
            (bool sentLP, ) = payable(address(coveragePool)).call{value: lpShare}("");
            require(sentLP, "Coverage pool fee transfer failed");
        }
        if (stakerShare > 0) {
            stakingContract.distributeRewards{value: stakerShare}(stakerShare);
        }
        emit FeeDistributed(feeAmount, lpShare, stakerShare);
    }

    // Process and reduce the user's locked fee entries during redemption.
    function _processLockEntries(address user, uint256 cEthToRedeem) internal returns (uint256 totalFee) {
        uint256 remaining = cEthToRedeem;
        LockInfo[] storage locks = lockInfo[user];
        uint256 i = 0;
        while (i < locks.length && remaining > 0) {
            LockInfo storage lockItem = locks[i];
            if (block.timestamp >= lockItem.lockTimestamp + lockItem.lockDuration) {
                uint256 amountHere = lockItem.cEthAmount <= remaining ? lockItem.cEthAmount : remaining;
                uint256 chunkFee = (lockItem.remainingFee * amountHere) / lockItem.cEthAmount;
                totalFee += chunkFee;
                lockItem.remainingFee -= chunkFee;
                lockItem.cEthAmount -= amountHere;
                remaining -= amountHere;
                if (lockItem.cEthAmount == 0) {
                    locks[i] = locks[locks.length - 1];
                    locks.pop();
                } else {
                    i++;
                }
            } else {
                i++;
            }
        }
        require(remaining == 0, "Still locked cETH left");
    }

    function getUnlockedCEthAmount(address user) public view returns (uint256) {
        LockInfo[] storage locks = lockInfo[user];
        uint256 totalUnlocked = 0;
        for (uint256 i = 0; i < locks.length; i++) {
            if (block.timestamp >= locks[i].lockTimestamp + locks[i].lockDuration) {
                totalUnlocked += locks[i].cEthAmount;
            }
        }
        return totalUnlocked;
    }

    /**
     * @notice If ETH price drops below the locked price before expiration, the NFT holder can claim coverage.
     * The payout is calculated in AUSD (using the difference between the locked price and current price)
     * and is paid out directly in AUSD from the coverage pool.
     */
    function claimCoverage(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not NFT owner");
        CoverageNFT memory nftData = coverageNFTs[tokenId];
        require(block.timestamp <= nftData.mintTimestamp + nftData.expirationPeriod, "Coverage expired");

        uint256 currentPrice = ethPriceOracle.getPrice();
        require(currentPrice < nftData.lockedPrice, "No price drop");

        uint256 priceDifference = nftData.lockedPrice - currentPrice;
        uint256 ausdPayout = (priceDifference * nftData.cEthAmount) / 1e18;
        coveragePool.payOutCoverage(msg.sender, ausdPayout);

        _burn(tokenId);
        delete coverageNFTs[tokenId];
    }

    function burnExpiredNFT(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not NFT owner");
        CoverageNFT memory nftData = coverageNFTs[tokenId];
        require(block.timestamp > nftData.mintTimestamp + nftData.expirationPeriod, "Not expired");

        _burn(tokenId);
        delete coverageNFTs[tokenId];
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        ownerOf(tokenId); // Revert if token doesn't exist
        return "";
    }

    function tokensOfOwner(address o) external view returns (uint256[] memory) {
        uint256 count = balanceOf(o);
        uint256[] memory tokenIds = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            tokenIds[i] = tokenOfOwnerByIndex(o, i);
        }
        return tokenIds;
    }

    function transferOwnership(address newOwner) external onlyOwner {
    require(newOwner != address(0), "New owner cannot be zero address");
    owner = newOwner;
}

function setStakingContract(address _stakingContract) external onlyOwner {
    require(_stakingContract != address(0), "Invalid staking address");
    stakingContract = IAgioStaking(_stakingContract);
}



    // Storage gap for upgradeability.
    uint256[50] private __gap;
}
