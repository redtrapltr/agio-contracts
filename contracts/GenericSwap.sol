// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts-upgradeable/token/ERC20/IERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC721/extensions/ERC721EnumerableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/CountersUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

interface IPriceOracle {
    function getPrice() external view returns (uint256);
}

interface IFeeManager {
    function calculateFeeRate(
        uint256 totalCoveredInAUSD,
        uint256 ausdLiquidity,
        uint256 expirationPeriod,
        uint256 lockPeriod
    ) external view returns (uint256 feeRate);
}

interface ICGenericToken is IERC20Upgradeable {
    function mint(address account, uint256 amount) external;
    function burn(address account, uint256 amount) external;
}

interface IGenericCoveragePool {
    function getTotalLiquidity() external view returns (uint256);
    function payOutCoverage(address to, uint256 amount) external;
    function depositFees(uint256 amountAUSD) external;
}

interface IStaking {
    function depositReward(address rewardToken, uint256 amount) external payable;
}

contract GenericSwap is Initializable, ERC721EnumerableUpgradeable {
    using CountersUpgradeable for CountersUpgradeable.Counter;

    IERC20Upgradeable public assetToken; // Token users want to cover (e.g. AGIO/WBTC)
    IPriceOracle public priceOracle;     // Oracle for this asset
    IFeeManager public feeManager;       // Shared or per-asset
    ICGenericToken public cToken;        // Covered token (1:1 with asset)
    IGenericCoveragePool public coveragePool;
    IStaking public stakingContract;     // Rewards for stakers in this asset
    address public owner;

    // Limits and parameters
    uint256 public maxTotalAssetExchanged;
    uint256 public totalAssetExchanged;
    uint256 public liquidityProviderFeePercent;
    uint256 public stakerFeePercent;
    uint256 public maxCoverageRatio; // e.g. 2e18
    uint256 public minLockTime;
    uint256 public minExpirationTime;

    struct CoverageNFT {
        uint256 cTokenAmount;
        uint256 lockedPrice;
        uint256 mintTimestamp;
        uint256 expirationPeriod;
        uint256 lockPeriod;
    }

    struct LockInfo {
        uint256 cTokenAmount;
        uint256 lockTimestamp;
        uint256 lockDuration;
        uint256 remainingFee;
    }

    struct SwapParams {
        uint256 assetAmount;
        uint256 lockPeriod;
        uint256 expirationPeriod;
    }

    mapping(uint256 => CoverageNFT) public coverageNFTs;
    mapping(address => LockInfo[]) public lockInfo;

    CountersUpgradeable.Counter private _tokenIdCounter;

    // ===== Events =====
    event FeeDistributed(uint256 feeAmount, uint256 liquidityShare, uint256 stakerShare);
    event CoverageNFTMinted(address indexed user, uint256 indexed tokenId, uint256 cTokenAmount, uint256 expirationPeriod);
    event SwapAssetForCAsset(
        address indexed user,
        uint256 assetAmount,
        uint256 cTokenAmount,
        uint256 feeApplied,
        uint256 lockPeriod,
        uint256 expirationPeriod
    );
    event SwapCAssetForAsset(
        address indexed user,
        uint256 cTokenAmount,
        uint256 assetAmountReceived,
        uint256 feeApplied
    );
    event MinLockAndExpirationTimesUpdated(uint256 newMinLockTime, uint256 newMinExpirationTime);

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    function initialize(
        address _assetToken,
        address _priceOracle,
        address _feeManager,
        address _stakingContract,
        address _cToken,
        address _coveragePool
    ) public initializer {
        __ERC721_init("CoverageNFT", "cNFT");
        __ERC721Enumerable_init();
        assetToken = IERC20Upgradeable(_assetToken);
        priceOracle = IPriceOracle(_priceOracle);
        feeManager = IFeeManager(_feeManager);
        stakingContract = IStaking(_stakingContract);
        cToken = ICGenericToken(_cToken);
        coveragePool = IGenericCoveragePool(_coveragePool);
        owner = msg.sender;
        liquidityProviderFeePercent = 70;
        stakerFeePercent = 30;
        maxCoverageRatio = 2e18;
        minLockTime = 7 days;
        minExpirationTime = 7 days;
    }

    // ========== Owner/Admin Setters ==========
    function setMaxTotalAssetExchanged(uint256 _maxTotalAssetExchanged) external onlyOwner {
        maxTotalAssetExchanged = _maxTotalAssetExchanged;
    }
    function setFeeDistribution(uint256 lpPercent, uint256 stakerPercent) external onlyOwner {
        require(lpPercent + stakerPercent == 100, "Total != 100%");
        liquidityProviderFeePercent = lpPercent;
        stakerFeePercent = stakerPercent;
    }
    function setMaxCoverageRatio(uint256 _maxCoverageRatio) external onlyOwner {
        require(_maxCoverageRatio > 0, "Invalid ratio");
        maxCoverageRatio = _maxCoverageRatio;
    }
    function setMinLockAndExpirationTimes(uint256 _minLock, uint256 _minExpire) external onlyOwner {
        require(_minLock > 0, "minLock");
        require(_minExpire >= _minLock, "expire >= lock");
        minLockTime = _minLock;
        minExpirationTime = _minExpire;
        emit MinLockAndExpirationTimesUpdated(_minLock, _minExpire);
    }
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Zero address");
        owner = newOwner;
    }

    // ========== Main Swap: Asset -> cToken ==========
    function swapAssetForCAsset(SwapParams calldata params) external {
        _validateSwapParams(params.assetAmount, params.lockPeriod, params.expirationPeriod);

        (uint256 fee, uint256 effectiveAmount) = _calculateFees(params.assetAmount, params.lockPeriod, params.expirationPeriod);

        uint256 halfFee = (fee + 1) / 2;
        uint256 otherHalfFee = fee - halfFee;

        require(assetToken.transferFrom(msg.sender, address(this), params.assetAmount), "Asset transfer failed");

        totalAssetExchanged += effectiveAmount;

        // Mint cToken and record lock/NFT
        _mintCTokenAndRecordLock(
            msg.sender,
            effectiveAmount,
            params.lockPeriod,
            otherHalfFee,
            priceOracle.getPrice(),
            params.expirationPeriod
        );

        _distributeImmediateFees(halfFee);

        emit SwapAssetForCAsset(
            msg.sender,
            params.assetAmount,
            effectiveAmount,
            fee,
            params.lockPeriod,
            params.expirationPeriod
        );
    }

    // ========== Fee Calculation ==========
    function _calculateFees(uint256 assetAmt, uint256 lockP, uint256 expP) internal view returns (uint256 fee, uint256 effectiveAmt) {
        uint256 assetPrice = priceOracle.getPrice();
        uint256 ausdLiquidity = coveragePool.getTotalLiquidity();
        uint256 cTokenSupply = cToken.totalSupply();

        uint256 totalCoveredInAUSD = (cTokenSupply * assetPrice) / 1e18;
        uint256 assetValueInAUSD = (assetAmt * assetPrice) / 1e18;

        uint256 feeRate = feeManager.calculateFeeRate(
            totalCoveredInAUSD + assetValueInAUSD,
            ausdLiquidity,
            expP,
            lockP
        );

        fee = (feeRate * assetAmt) / 1e18;
        effectiveAmt = assetAmt - fee;
        require(effectiveAmt > 0, "Effective amount == 0");
    }

        // Validate swap parameters (called internally)
    function _validateSwapParams(uint256 assetAmt, uint256 lockP, uint256 expP) internal view {
        require(assetAmt > 0, "Asset amount > 0");
        require(lockP >= minLockTime, "Lock time must be >= minLockTime");
        require(expP >= minExpirationTime, "Expiration must be >= minExpirationTime");
        require(lockP > 0 && lockP <= expP, "Invalid lock period");
        require(expP <= 365 days, "Expiration too long");
        require(totalAssetExchanged + assetAmt <= maxTotalAssetExchanged, "Exceeds max exchange");

        require(coveragePool.getTotalLiquidity() > 0, "No liquidity available");
        require(priceOracle.getPrice() > 0, "Asset price is zero");

        // Calculate max coverage ratio
        uint256 cTokenSupply = cToken.totalSupply();
        uint256 assetPrice = priceOracle.getPrice();
        uint256 ausdLiquidity = coveragePool.getTotalLiquidity();

        uint256 nextCoverage = (((cTokenSupply * assetPrice) / 1e18) + ((assetAmt * assetPrice) / 1e18)) * 1e18 / ausdLiquidity;
        require(nextCoverage <= maxCoverageRatio, "Exceeds max coverage ratio");
    }


    function _mintCTokenAndRecordLock(
        address user,
        uint256 effectiveAmt,
        uint256 lockP,
        uint256 otherHalfFee,
        uint256 assetPrice,
        uint256 expP
    ) internal {
        cToken.mint(user, effectiveAmt);

        lockInfo[user].push(LockInfo({
            cTokenAmount: effectiveAmt,
            lockTimestamp: block.timestamp,
            lockDuration: lockP,
            remainingFee: otherHalfFee
        }));

        uint256 tokenId = _tokenIdCounter.current();
        _safeMint(user, tokenId);
        coverageNFTs[tokenId] = CoverageNFT({
            cTokenAmount: effectiveAmt,
            lockedPrice: assetPrice,
            mintTimestamp: block.timestamp,
            expirationPeriod: expP,
            lockPeriod: lockP
        });
        _tokenIdCounter.increment();

        emit CoverageNFTMinted(user, tokenId, effectiveAmt, expP);
    }

    // ========== Fee Distribution ==========
    function _distributeImmediateFees(uint256 halfFee) internal {
        uint256 lpShare = (halfFee * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = halfFee - lpShare;

        if (lpShare > 0) {
            require(assetToken.transfer(address(coveragePool), lpShare), "LP fee transfer fail");
            coveragePool.depositFees(lpShare);
        }
        if (stakerShare > 0) {
            require(assetToken.approve(address(stakingContract), stakerShare), "Approval failed");
            stakingContract.depositReward(address(assetToken), stakerShare);
        }

        emit FeeDistributed(halfFee, lpShare, stakerShare);
    }

    // ========== Swap Back: cToken -> Asset ==========
    function swapCAssetForAsset(uint256 cTokenAmount) external {
        require(cToken.balanceOf(msg.sender) >= cTokenAmount, "Insufficient cToken");
        uint256 unlockedCAsset = getUnlockedCAssetAmount(msg.sender);
        require(unlockedCAsset >= cTokenAmount, "Not enough unlocked");

        cToken.burn(msg.sender, cTokenAmount);

        uint256 totalFeeToDeduct = _processLockEntries(msg.sender, cTokenAmount);
        uint256 effectiveAsset = cTokenAmount - totalFeeToDeduct;
        require(effectiveAsset > 0, "All locked in fee?");

        require(assetToken.transfer(msg.sender, effectiveAsset), "Asset transfer failed");

        _distributeFees(totalFeeToDeduct);

        emit SwapCAssetForAsset(msg.sender, cTokenAmount, effectiveAsset, totalFeeToDeduct);
    }

    // ========== Lock Fee Management ==========
    function _processLockEntries(address user, uint256 cTokenAmt) internal returns (uint256 totalFeeToDeduct) {
        uint256 remaining = cTokenAmt;
        LockInfo[] storage locks = lockInfo[user];
        uint256 i = 0;
        while (i < locks.length && remaining > 0) {
            LockInfo storage lockItem = locks[i];
            if (block.timestamp >= lockItem.lockTimestamp + lockItem.lockDuration) {
                uint256 amountToProcess = lockItem.cTokenAmount <= remaining ? lockItem.cTokenAmount : remaining;
                uint256 feeForThisLock = (lockItem.remainingFee * amountToProcess) / lockItem.cTokenAmount;
                totalFeeToDeduct += feeForThisLock;
                lockItem.remainingFee -= feeForThisLock;
                lockItem.cTokenAmount -= amountToProcess;
                remaining -= amountToProcess;
                if (lockItem.cTokenAmount == 0) {
                    locks[i] = locks[locks.length - 1];
                    locks.pop();
                } else {
                    i++;
                }
            } else {
                i++;
            }
        }
        require(remaining == 0, "Still locked");
    }

    function getUnlockedCAssetAmount(address user) public view returns (uint256) {
        LockInfo[] storage locks = lockInfo[user];
        uint256 totalUnlocked = 0;
        for (uint256 i = 0; i < locks.length; i++) {
            if (block.timestamp >= locks[i].lockTimestamp + locks[i].lockDuration) {
                totalUnlocked += locks[i].cTokenAmount;
            }
        }
        return totalUnlocked;
    }

    // ========== Distribute Final Fees ==========
    function _distributeFees(uint256 feeAmount) internal {
        uint256 lpShare = (feeAmount * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = feeAmount - lpShare;

        if (lpShare > 0) {
            require(assetToken.transfer(address(coveragePool), lpShare), "LP fee transfer fail");
            coveragePool.depositFees(lpShare);
        }
        if (stakerShare > 0) {
            require(assetToken.approve(address(stakingContract), stakerShare), "Approval fail");
            stakingContract.depositReward(address(assetToken), stakerShare);
        }
        emit FeeDistributed(feeAmount, lpShare, stakerShare);
    }

    // ========== Coverage Claim (NFT) ==========
    function claimCoverage(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not NFT owner");
        CoverageNFT memory nftData = coverageNFTs[tokenId];
        require(block.timestamp <= nftData.mintTimestamp + nftData.expirationPeriod, "Coverage expired");

        uint256 currentPrice = priceOracle.getPrice();
        require(currentPrice < nftData.lockedPrice, "No price drop");

        uint256 priceDifference = nftData.lockedPrice - currentPrice;
        uint256 ausdAmount = (priceDifference * nftData.cTokenAmount) / 1e18;

        coveragePool.payOutCoverage(msg.sender, ausdAmount);

        _burn(tokenId);
        delete coverageNFTs[tokenId];
    }

    // ========== NFT Management ==========
    function burnExpiredNFT(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not NFT owner");
        CoverageNFT memory nftData = coverageNFTs[tokenId];
        require(block.timestamp > nftData.mintTimestamp + nftData.expirationPeriod, "Not expired");

        _burn(tokenId);
        delete coverageNFTs[tokenId];
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        ownerOf(tokenId); // Revert if token doesn't exist.
        return "";
    }
    function tokensOfOwner(address o) external view returns (uint256[] memory) {
        uint256 tokenCount = balanceOf(o);
        uint256[] memory tokenIds = new uint256[](tokenCount);
        for (uint256 i = 0; i < tokenCount; i++) {
            tokenIds[i] = tokenOfOwnerByIndex(o, i);
        }
        return tokenIds;
    }
}
