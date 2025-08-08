// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

// Import upgradeable versions of the required contracts and libraries.
import "@openzeppelin/contracts-upgradeable/token/ERC20/IERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC721/extensions/ERC721EnumerableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/CountersUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

/// @dev Interface for the AGIO price oracle.
interface IAgioPriceOracle {
    function getPrice() external view returns (uint256);
}

/// @dev Interface for the fee manager.
interface IFeeManager {
    function calculateFeeRate(
        uint256 totalAgioCoveredInAUSD,
        uint256 ausdLiquidity,
        uint256 expirationPeriod,
        uint256 lockPeriod
    ) external view returns (uint256 feeRate);
}

/// @dev Interface for the cAGIO token.
interface ICAgioToken is IERC20Upgradeable {
    function mint(address account, uint256 amount) external;
    function burn(address account, uint256 amount) external;
}

/// @dev New staking interface for MultiRewardStaking that includes depositReward.
interface IStaking {
    function depositReward(address rewardToken, uint256 amount) external payable;
}

/// @dev Interface for the AGIO coverage pool.
interface ICAgioCoveragePool {
    function getTotalLiquidity() external view returns (uint256);
    function payOutCoverage(address to, uint256 amount) external;
    function receiveFees(uint256 amount) external;
}

contract AgioSwapV2 is Initializable, ERC721EnumerableUpgradeable {
    using CountersUpgradeable for CountersUpgradeable.Counter;

    // Token and contract references.
    IERC20Upgradeable public agioToken;
    IAgioPriceOracle public agioPriceOracle;
    IFeeManager public feeManager;
    ICAgioToken public cAgioToken;
    ICAgioCoveragePool public coveragePool;
    IStaking public stakingContract; // Updated staking interface.
    address public owner;

    // Exchange limits.
    uint256 public maxTotalAgioExchange;
    uint256 public totalAgioExchanged;

    // Fee distribution percentages.
    uint256 public liquidityProviderFeePercent; // Will be set in initializer.
    uint256 public stakerFeePercent;            // Will be set in initializer.

    // Maximum coverage ratio (e.g., 2e18 means 200%).
    uint256 public maxCoverageRatio;           // Will be set in initializer.

    // Minimum lock and expiration times.
    uint256 public minLockTime;                // Will be set in initializer.
    uint256 public minExpirationTime;          // Will be set in initializer.

    // Structures.
    struct CoverageNFT {
        uint256 cAgioAmount;
        uint256 lockedPrice;
        uint256 mintTimestamp;
        uint256 expirationPeriod;
        uint256 lockPeriod;
    }

    struct LockInfo {
        uint256 cAgioAmount;
        uint256 lockTimestamp;
        uint256 lockDuration;
        uint256 remainingFee;
    }

    struct SwapParams {
        uint256 agioAmount;
        uint256 lockPeriod;
        uint256 expirationPeriod;
    }

    mapping(uint256 => CoverageNFT) public coverageNFTs;
    mapping(address => LockInfo[]) public lockInfo;

    CountersUpgradeable.Counter private _tokenIdCounter;

    // Events.
    event FeeDistributed(uint256 feeAmount, uint256 liquidityShare, uint256 stakerShare);
    event CoverageNFTMinted(address indexed owner, uint256 indexed tokenId, uint256 cAgioAmount, uint256 expirationPeriod);
    event SwapAgioForCAgio(
        address indexed user,
        uint256 agioAmount,
        uint256 cAgioAmount,
        uint256 feeApplied,
        uint256 lockPeriod,
        uint256 expirationPeriod
    );
    event SwapCAgioForAgio(
        address indexed user,
        uint256 cAgioAmount,
        uint256 agioAmountReceived,
        uint256 feeApplied
    );
    event MinLockAndExpirationTimesUpdated(uint256 newMinLockTime, uint256 newMinExpirationTime);

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }

    /// @notice Initializer function replaces the constructor.
    function initialize(
        address _agioToken,
        address _agioPriceOracle,
        address _feeManager,
        address _stakingContract,
        address _cAgioToken,
        address _coveragePool
    ) public initializer {
        __ERC721_init("CoverageNFT", "cNFT");
        __ERC721Enumerable_init();
        agioToken = IERC20Upgradeable(_agioToken);
        agioPriceOracle = IAgioPriceOracle(_agioPriceOracle);
        feeManager = IFeeManager(_feeManager);
        stakingContract = IStaking(_stakingContract);
        cAgioToken = ICAgioToken(_cAgioToken);
        coveragePool = ICAgioCoveragePool(_coveragePool);
        owner = msg.sender;
        // Set initial parameters
        liquidityProviderFeePercent = 70;
        stakerFeePercent = 30;
        maxCoverageRatio = 2e18;
        minLockTime = 7 days;
        minExpirationTime = 7 days;
    }

    // Owner functions.
    function setMaxTotalAgioExchange(uint256 _maxTotalAgioExchange) external onlyOwner {
        maxTotalAgioExchange = _maxTotalAgioExchange;
    }

    function setFeeDistribution(uint256 liquidityProviderPercent, uint256 stakerPercent) external onlyOwner {
        require(liquidityProviderPercent + stakerPercent == 100, "Total must be 100%");
        liquidityProviderFeePercent = liquidityProviderPercent;
        stakerFeePercent = stakerPercent;
    }

    function setMaxCoverageRatio(uint256 _maxCoverageRatio) external onlyOwner {
        require(_maxCoverageRatio > 0, "Invalid max coverage ratio");
        maxCoverageRatio = _maxCoverageRatio;
    }

    function setMinLockAndExpirationTimes(uint256 _minLockTime, uint256 _minExpirationTime) external onlyOwner {
        require(_minLockTime > 0, "Min lock time must be > 0");
        require(_minExpirationTime >= _minLockTime, "Expiration must be >= lock time");
        minLockTime = _minLockTime;
        minExpirationTime = _minExpirationTime;
        emit MinLockAndExpirationTimesUpdated(_minLockTime, _minExpirationTime);
    }

    // Swap AGIO for cAGIO.
    function swapAgioForCAgio(SwapParams calldata params) external {
        _validateSwapParams(params.agioAmount, params.lockPeriod, params.expirationPeriod);

        (uint256 fee, uint256 effectiveAgio) = _calculateFees(params.agioAmount, params.lockPeriod, params.expirationPeriod);

        uint256 halfFee = (fee + 1) / 2;
        uint256 otherHalfFee = fee - halfFee;

        require(agioToken.transferFrom(msg.sender, address(this), params.agioAmount), "AGIO transfer failed");

        totalAgioExchanged += effectiveAgio;

        _mintCagionAndRecordLock(
            msg.sender,
            effectiveAgio,
            params.lockPeriod,
            otherHalfFee,
            agioPriceOracle.getPrice(),
            params.expirationPeriod
        );

        _distributeImmediateFees(halfFee);

        emit SwapAgioForCAgio(
            msg.sender,
            params.agioAmount,
            effectiveAgio,
            fee,
            params.lockPeriod,
            params.expirationPeriod
        );
    }

    // Internal fee calculation.
    function _calculateFees(uint256 agioAmt, uint256 lockP, uint256 expP) internal view returns (uint256 fee, uint256 effectiveAgio) {
        uint256 agioPrice = agioPriceOracle.getPrice();
        uint256 ausdLiquidity = coveragePool.getTotalLiquidity();
        uint256 cAgioSupply = cAgioToken.totalSupply();

        uint256 totalAgioCoveredInAUSD = (cAgioSupply * agioPrice) / 1e18;
        uint256 agioValueInAUSD = (agioAmt * agioPrice) / 1e18;

        uint256 feeRate = feeManager.calculateFeeRate(
            totalAgioCoveredInAUSD + agioValueInAUSD,
            ausdLiquidity,
            expP,
            lockP
        );

        fee = (feeRate * agioAmt) / 1e18;
        effectiveAgio = agioAmt - fee;
        require(effectiveAgio > 0, "Effective AGIO must be > 0");
    }

    // Mint cAGIO tokens, record NFT and lock details.
    function _mintCagionAndRecordLock(
        address user,
        uint256 effectiveAgio,
        uint256 lockP,
        uint256 otherHalfFee,
        uint256 agioPrice,
        uint256 expP
    ) internal {
        cAgioToken.mint(user, effectiveAgio);

        lockInfo[user].push(LockInfo({
            cAgioAmount: effectiveAgio,
            lockTimestamp: block.timestamp,
            lockDuration: lockP,
            remainingFee: otherHalfFee
        }));

        uint256 tokenId = _tokenIdCounter.current();
        _safeMint(user, tokenId);
        coverageNFTs[tokenId] = CoverageNFT({
            cAgioAmount: effectiveAgio,
            lockedPrice: agioPrice,
            mintTimestamp: block.timestamp,
            expirationPeriod: expP,
            lockPeriod: lockP
        });
        _tokenIdCounter.increment();

        emit CoverageNFTMinted(user, tokenId, effectiveAgio, expP);
    }

    // Internal fee distribution: send LP share to coverage pool and staker share to staking contract.
    function _distributeImmediateFees(uint256 halfFee) internal {
        uint256 lpShare = (halfFee * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = halfFee - lpShare;

        if (lpShare > 0) {
            require(agioToken.transfer(address(coveragePool), lpShare), "Transfer to coverage pool failed");
            coveragePool.receiveFees(lpShare);
        }
        if (stakerShare > 0) {
            require(agioToken.approve(address(stakingContract), stakerShare), "Approval failed");
            stakingContract.depositReward(address(agioToken), stakerShare);
        }

        emit FeeDistributed(halfFee, lpShare, stakerShare);
    }

    // Validate swap parameters.
    function _validateSwapParams(uint256 agioAmt, uint256 lockP, uint256 expP) internal view {
        require(agioAmt > 0, "AGIO amount > 0");
        require(lockP >= minLockTime, "Lock time must be >= minLockTime");
        require(expP >= minExpirationTime, "Expiration must be >= minExpirationTime");
        require(lockP > 0 && lockP <= expP, "Invalid lock period");
        require(expP <= 365 days, "Expiration too long");
        require(totalAgioExchanged + agioAmt <= maxTotalAgioExchange, "Exceeds max AGIO exchange");

        require(coveragePool.getTotalLiquidity() > 0, "No liquidity available");
        require(agioPriceOracle.getPrice() > 0, "AGIO price is zero");

        require(
            (((cAgioToken.totalSupply() * agioPriceOracle.getPrice()) / 1e18) + ((agioAmt * agioPriceOracle.getPrice()) / 1e18)) * 1e18 / coveragePool.getTotalLiquidity() <= maxCoverageRatio,
            "Exceeds max coverage ratio"
        );
    }

    // Swap cAGIO back to AGIO.
    function swapCAgioForAgio(uint256 cAgioAmount) external {
        require(cAgioToken.balanceOf(msg.sender) >= cAgioAmount, "Insufficient cAGIO balance");

        uint256 unlockedCAgioAmount = getUnlockedCAgioAmount(msg.sender);
        require(unlockedCAgioAmount >= cAgioAmount, "Not enough unlocked cAGIO");

        cAgioToken.burn(msg.sender, cAgioAmount);

        uint256 totalFeeToDeduct = _processLockEntries(msg.sender, cAgioAmount);

        uint256 effectiveAgioAmount = cAgioAmount - totalFeeToDeduct;
        require(effectiveAgioAmount > 0, "Effective AGIO amount must be > 0");

        require(agioToken.transfer(msg.sender, effectiveAgioAmount), "AGIO transfer failed");

        _distributeFees(totalFeeToDeduct);

        emit SwapCAgioForAgio(msg.sender, cAgioAmount, effectiveAgioAmount, totalFeeToDeduct);
    }

    // Process lock entries during cAGIO to AGIO swap.
    function _processLockEntries(address user, uint256 cAgioAmount) internal returns (uint256 totalFeeToDeduct) {
        uint256 remainingCAgioToBurn = cAgioAmount;
        LockInfo[] storage locks = lockInfo[user];
        uint256 i = 0;

        while (i < locks.length && remainingCAgioToBurn > 0) {
            LockInfo storage lockItem = locks[i];
            if (block.timestamp >= lockItem.lockTimestamp + lockItem.lockDuration) {
                uint256 amountToProcess = lockItem.cAgioAmount <= remainingCAgioToBurn ? lockItem.cAgioAmount : remainingCAgioToBurn;
                uint256 feeForThisLock = (lockItem.remainingFee * amountToProcess) / lockItem.cAgioAmount;
                totalFeeToDeduct += feeForThisLock;
                lockItem.remainingFee -= feeForThisLock;
                lockItem.cAgioAmount -= amountToProcess;
                remainingCAgioToBurn -= amountToProcess;
                if (lockItem.cAgioAmount == 0) {
                    locks[i] = locks[locks.length - 1];
                    locks.pop();
                } else {
                    i++;
                }
            } else {
                i++;
            }
        }
        require(remainingCAgioToBurn == 0, "Can't burn all cAGIO due to lock");
    }

    function getUnlockedCAgioAmount(address user) public view returns (uint256) {
        LockInfo[] storage locks = lockInfo[user];
        uint256 totalUnlocked = 0;
        for (uint256 i = 0; i < locks.length; i++) {
            if (block.timestamp >= locks[i].lockTimestamp + locks[i].lockDuration) {
                totalUnlocked += locks[i].cAgioAmount;
            }
        }
        return totalUnlocked;
    }

    // Distribute final fees.
    function _distributeFees(uint256 feeAmount) internal {
        uint256 liquidityProviderShare = (feeAmount * liquidityProviderFeePercent) / 100;
        uint256 stakerShare = feeAmount - liquidityProviderShare;

        if (liquidityProviderShare > 0) {
            require(agioToken.transfer(address(coveragePool), liquidityProviderShare), "Transfer to coverage pool failed");
            coveragePool.receiveFees(liquidityProviderShare);
        }
        if (stakerShare > 0) {
            require(agioToken.approve(address(stakingContract), stakerShare), "Approval failed");
            stakingContract.depositReward(address(agioToken), stakerShare);
        }

        emit FeeDistributed(feeAmount, liquidityProviderShare, stakerShare);
    }

    // Coverage claim.
    function claimCoverage(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not NFT owner");
        CoverageNFT memory nftData = coverageNFTs[tokenId];
        require(block.timestamp <= nftData.mintTimestamp + nftData.expirationPeriod, "Coverage expired");

        uint256 currentPrice = agioPriceOracle.getPrice();
        require(currentPrice < nftData.lockedPrice, "No price drop");

        uint256 priceDifference = nftData.lockedPrice - currentPrice;
        uint256 ausdAmount = (priceDifference * nftData.cAgioAmount) / 1e18;

        coveragePool.payOutCoverage(msg.sender, ausdAmount);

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
