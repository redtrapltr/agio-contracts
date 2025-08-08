// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IPriceOracle {
    function getPrice() external view returns (uint256); // returns price in 1e18 (e.g. USD)
}

contract GenericCoveragePool is Initializable, UUPSUpgradeable {
    // ===== Parameters set per asset =====
    IERC20 public assetToken;           // The asset this pool covers (e.g. WBTC, AGIO)
    IERC20 public ausdToken;            // The AUSD token for liquidity and payouts
    IPriceOracle public priceOracle;    // Oracle for asset price in USD (1e18)
    address public owner;
    address public swapContract;        // Only this contract can trigger fee deposits and payouts

    // ===== Epoch-based accounting =====
    struct Epoch {
        uint256 totalDeposits;  // total AUSD in this epoch
        uint256 freeLiquidity;  // remaining (after claims) available to withdraw in this epoch
        bool closed;
    }
    uint256 public currentEpoch;
    mapping(uint256 => Epoch) public epochs;
    mapping(address => mapping(uint256 => uint256)) public userEpochDeposits; // user => epoch => amount

    // ===== Reward Distribution =====
    uint256 public rewardPerTokenStored;
    uint256 public lastUpdateTime;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;
    uint256 public releaseRatePerDay;         // e.g. 10% per day (1e17)
    uint256 public totalAccumulatedFees;      // fees (AUSD) to distribute
    mapping(address => uint256) public userLastUpdateTime;

    // ===== Events =====
    event LiquidityDeposited(address indexed provider, uint256 amount);
    event LiquidityWithdrawn(address indexed provider, uint256 amount);
    event FeesReceived(uint256 amountAUSD);
    event RewardClaimed(address indexed provider, uint256 rewardAUSD);
    event CoveragePayout(address indexed claimant, uint256 ausdAmount);
    event EpochClosed(uint256 epoch, uint256 remainingFreeLiquidity);

    // ===== Modifiers =====
    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }
    modifier onlySwap() {
        require(msg.sender == swapContract, "Not swap");
        _;
    }

    // ===== Initialize for factory =====
    function initialize(
        address _assetToken,
        address _ausdToken,
        address _oracle
    ) public initializer {
        assetToken = IERC20(_assetToken);
        ausdToken = IERC20(_ausdToken);
        priceOracle = IPriceOracle(_oracle);
        owner = msg.sender;
        lastUpdateTime = block.timestamp;
        releaseRatePerDay = 1e17; // 10% per day default

        currentEpoch = 1;
        epochs[currentEpoch] = Epoch({
            totalDeposits: 0,
            freeLiquidity: 0,
            closed: false
        });
    }

    function _authorizeUpgrade(address newImpl) internal override onlyOwner {}

    function setSwapContract(address _swap) external onlyOwner {
        swapContract = _swap;
    }

    function setReleaseRatePerDay(uint256 _rate) external onlyOwner {
        require(_rate <= 1e18, "Too high");
        releaseRatePerDay = _rate;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Zero address");
        owner = newOwner;
    }

    // ===== Fee deposit from swap (fees in AUSD) =====
    function depositFees(uint256 amountAUSD) external onlySwap {
        require(amountAUSD > 0, "Zero");
        _updateRewardPerToken();
        totalAccumulatedFees += amountAUSD;
        emit FeesReceived(amountAUSD);
    }

    // ===== Liquidity Provider (LP) Interface =====

    // Deposit AUSD to provide coverage liquidity for this asset
    function depositAUSD(uint256 amount) external {
        require(amount > 0, "Zero amount");
        require(ausdToken.transferFrom(msg.sender, address(this), amount), "AUSD transfer fail");

        _updateReward(msg.sender);

        Epoch storage ep = epochs[currentEpoch];
        require(!ep.closed, "Current epoch closed; wait for new");
        ep.totalDeposits += amount;
        ep.freeLiquidity += amount;
        userEpochDeposits[msg.sender][currentEpoch] += amount;

        emit LiquidityDeposited(msg.sender, amount);
    }

    // Withdraw available AUSD across all epochs (after loss events, may be < original)
    function withdrawAUSD(uint256 amount) external {
        require(amount > 0, "Zero amount");
        _updateReward(msg.sender);

        uint256 totalWithdrawable = getWithdrawableAmount(msg.sender);
        require(amount <= totalWithdrawable, "Exceeds available");

        uint256 remaining = amount;
        for (uint256 e = 1; e <= currentEpoch && remaining > 0; e++) {
            uint256 userDep = userEpochDeposits[msg.sender][e];
            if (userDep > 0) {
                Epoch storage ep = epochs[e];
                uint256 withdrawableFromEpoch = (userDep * ep.freeLiquidity) / ep.totalDeposits;
                if (withdrawableFromEpoch > 0) {
                    uint256 toWithdraw = withdrawableFromEpoch <= remaining ? withdrawableFromEpoch : remaining;
                    uint256 fraction = (toWithdraw * 1e18) / withdrawableFromEpoch;
                    uint256 depositReduction = (userDep * fraction) / 1e18;
                    if (depositReduction > userDep) {
                        depositReduction = userDep;
                    }
                    userEpochDeposits[msg.sender][e] -= depositReduction;
                    ep.totalDeposits -= depositReduction;
                    ep.freeLiquidity -= toWithdraw;
                    remaining -= toWithdraw;
                }
            }
        }
        require(ausdToken.transfer(msg.sender, amount), "AUSD transfer fail");
        emit LiquidityWithdrawn(msg.sender, amount);
    }

    function getWithdrawableAmount(address provider) public view returns (uint256 totalWithdrawable) {
        for (uint256 e = 1; e <= currentEpoch; e++) {
            uint256 userDep = userEpochDeposits[provider][e];
            if (userDep > 0) {
                Epoch memory ep = epochs[e];
                if (ep.totalDeposits > 0) {
                    uint256 withdrawableFromEpoch = (userDep * ep.freeLiquidity) / ep.totalDeposits;
                    totalWithdrawable += withdrawableFromEpoch;
                }
            }
        }
    }

    // ===== Reward Distribution (AUSD) =====

    function _updateRewardPerToken() internal {
        uint256 totalDeposits = totalDeposited();
        if (totalDeposits == 0) {
            lastUpdateTime = block.timestamp;
            return;
        }
        uint256 timeDiff = block.timestamp - lastUpdateTime;
        uint256 releaseAmount = (totalAccumulatedFees * releaseRatePerDay * timeDiff) / (1e18 * 1 days);
        if (releaseAmount > totalAccumulatedFees) {
            releaseAmount = totalAccumulatedFees;
        }
        rewardPerTokenStored += (releaseAmount * 1e18) / totalDeposits;
        totalAccumulatedFees -= releaseAmount;
        lastUpdateTime = block.timestamp;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 totalDeposits = totalDeposited();
        if (totalDeposits == 0) return rewardPerTokenStored;
        uint256 timeDiff = block.timestamp - lastUpdateTime;
        uint256 releaseAmount = (totalAccumulatedFees * releaseRatePerDay * timeDiff) / (1e18 * 1 days);
        if (releaseAmount > totalAccumulatedFees) {
            releaseAmount = totalAccumulatedFees;
        }
        return rewardPerTokenStored + ((releaseAmount * 1e18) / totalDeposits);
    }

    function earned(address account) public view returns (uint256) {
        uint256 accrued = rewards[account];
        uint256 totalUserDeposits = 0;
        for (uint256 e = 1; e <= currentEpoch; e++) {
            totalUserDeposits += userEpochDeposits[account][e];
        }
        if (totalUserDeposits > 0) {
            accrued += (totalUserDeposits * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18;
        }
        return accrued;
    }

    function _updateReward(address account) internal {
        _updateRewardPerToken();
        rewards[account] = earned(account);
        uint256 totalUserDeposits = 0;
        for (uint256 e = 1; e <= currentEpoch; e++) {
            totalUserDeposits += userEpochDeposits[account][e];
        }
        userRewardPerTokenPaid[account] = rewardPerTokenStored;
        userLastUpdateTime[account] = block.timestamp;
    }

    function claimRewards() external {
        _updateReward(msg.sender);
        uint256 rewardAUSD = rewards[msg.sender];
        require(rewardAUSD > 0, "No rewards");
        rewards[msg.sender] = 0;
        require(ausdToken.transfer(msg.sender, rewardAUSD), "AUSD transfer fail");
        emit RewardClaimed(msg.sender, rewardAUSD);
    }

    function totalDeposited() public view returns (uint256 sum) {
        for (uint256 e = 1; e <= currentEpoch; e++) {
            Epoch memory ep = epochs[e];
            sum += ep.freeLiquidity;
        }
    }

    function getTotalLiquidity() public view returns (uint256) {
        return ausdToken.balanceOf(address(this));
    }

    // ===== Coverage Claim & Epoch Closing (by swap contract) =====

    function payOutCoverage(address to, uint256 ausdAmount) external onlySwap {
        Epoch storage ep = epochs[currentEpoch];
        require(!ep.closed, "Epoch closed");
        if (ausdAmount >= ep.freeLiquidity) {
            ep.freeLiquidity = 0;
        } else {
            ep.freeLiquidity -= ausdAmount;
        }
        ep.closed = true;
        emit EpochClosed(currentEpoch, ep.freeLiquidity);

        currentEpoch++;
        epochs[currentEpoch] = Epoch({
            totalDeposits: 0,
            freeLiquidity: 0,
            closed: false
        });

        require(ausdToken.balanceOf(address(this)) >= ausdAmount, "Not enough AUSD");
        bool sent = ausdToken.transfer(to, ausdAmount);
        require(sent, "AUSD transfer fail");
        emit CoveragePayout(to, ausdAmount);
    }

    // ===== Storage gap for upgrades =====
    uint256[50] private __gap;
}
