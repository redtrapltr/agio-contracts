// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol"; 
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

interface IERC20 {
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @dev Interface for the Chainlink-based ETH price oracle.
interface IEthPriceOracle {
    function getPrice() external view returns (uint256);
}

/**
 * @title CEthCoveragePool
 * @notice A coverage pool for ETH-based coverage where LPs deposit AUSD (1 AUSD = 1 USD).
 * Liquidity is tracked on an epoch basis. When a coverage claim occurs, the current epoch is closed
 * (thereby applying the loss only to LPs who deposited in that epoch) and a new epoch is started.
 * Additionally, fees (collected in ETH by the CEthSwap contract) are converted into AUSD for reward accounting.
 */
contract CEthCoveragePool is Initializable, UUPSUpgradeable {
    // Token interfaces
    IERC20 public ausdToken;
    IERC20 public agioToken;
    IEthPriceOracle public ethPriceOracle;

    // Contract addresses
    address public owner;
    address public cEthSwapContract;  // Only this contract may trigger fee deposits and coverage payouts

    // ─────────────────────────────
    // Epoch-Based Accounting Variables
    // ─────────────────────────────
    struct Epoch {
        uint256 totalDeposits; // total AUSD deposited in this epoch
        uint256 freeLiquidity; // remaining liquidity (after claims) available to withdraw in this epoch
        bool closed;           // true if a claim has occurred in this epoch (and no new deposits can join)
    }
    uint256 public currentEpoch;
    // Each epoch's info is stored by its epoch number.
    mapping(uint256 => Epoch) public epochs;
    // For each user, record how much they deposited in each epoch.
    mapping(address => mapping(uint256 => uint256)) public userEpochDeposits;

    // ─────────────────────────────
    // Reward Distribution (Unchanged from your original code)
    // ─────────────────────────────
    uint256 public rewardPerTokenStored;
    uint256 public lastUpdateTime;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    uint256 public liquidityProviderReleaseRatePerDay; // e.g. 10% per day (scaled by 1e18)
    uint256 public totalAccumulatedFees; // fees (in AUSD) to be distributed over time

    mapping(address => uint256) public userLastUpdateTime;

    // ─────────────────────────────
    // Events
    // ─────────────────────────────
    event LiquidityDeposited(address indexed provider, uint256 amount);
    event LiquidityWithdrawn(address indexed provider, uint256 amount);
    event FeesReceived(uint256 amountAUSD);
    event RewardClaimed(address indexed provider, uint256 rewardETH);
    event CoveragePayout(address indexed claimant, uint256 ausdAmount, uint256 payoutETH);
    event EpochClosed(uint256 epoch, uint256 remainingFreeLiquidity);

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }
    modifier onlyCEthSwap() {
        require(msg.sender == cEthSwapContract, "Not authorized");
        _;
    }

    /**
     * @notice Initialize the upgradeable contract.
     * @param _ausdToken Address of the AUSD token.
     * @param _agioToken Address of the agio token.
     * @param _ethPriceOracle Address of the ETH price oracle.
     */
    function initialize(address _ausdToken, address _agioToken, address _ethPriceOracle) public initializer {
        ausdToken = IERC20(_ausdToken);
        agioToken = IERC20(_agioToken);
        ethPriceOracle = IEthPriceOracle(_ethPriceOracle);
        owner = msg.sender;
        lastUpdateTime = block.timestamp;
        // Set the release rate to 10% per day (scaled by 1e18)
        liquidityProviderReleaseRatePerDay = 1e17;

        // Initialize the first epoch.
        currentEpoch = 1;
        epochs[currentEpoch] = Epoch({
            totalDeposits: 0,
            freeLiquidity: 0,
            closed: false
        });
    }

    /**
     * @dev Authorization function for UUPS upgrades.
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    /// @notice Sets the CEthSwap contract address.
    function setCEthSwapContract(address _cEthSwapContract) external onlyOwner {
        cEthSwapContract = _cEthSwapContract;
    }

    /// @notice Adjust the daily release rate (scaled in 1e18) for fees distribution.
    function setLiquidityProviderReleaseRatePerDay(uint256 _rate) external onlyOwner {
        require(_rate <= 1e18, "Release rate cannot exceed 100%");
        liquidityProviderReleaseRatePerDay = _rate;
    }

    /**
     * @notice Called by the swap contract to deposit fee amounts.
     * This payable function converts the received ETH into AUSD (using the current price)
     * and adds the value to totalAccumulatedFees.
     */
    receive() external payable onlyCEthSwap {
        require(msg.value > 0, "No ETH received");
        _updateRewardPerToken();
        uint256 feeAUSD = (msg.value * ethPriceOracle.getPrice()) / 1e18;
        totalAccumulatedFees += feeAUSD;
        emit FeesReceived(feeAUSD);
    }

    // ─────────────────────────────
    // Epoch-Based Deposit & Withdrawal
    // ─────────────────────────────

    /// @notice LPs deposit AUSD into the pool in the current epoch.
    function depositAUSD(uint256 amount) external {
        require(amount > 0, "Amount must be > 0");
        require(ausdToken.transferFrom(msg.sender, address(this), amount), "AUSD transfer failed");

        _updateReward(msg.sender);

        Epoch storage ep = epochs[currentEpoch];
        require(!ep.closed, "Current epoch is closed; wait for new epoch");
        ep.totalDeposits += amount;
        ep.freeLiquidity += amount;
        userEpochDeposits[msg.sender][currentEpoch] += amount;

        emit LiquidityDeposited(msg.sender, amount);
    }

    /// @notice LPs withdraw their deposited AUSD from all epochs they participated in.
    function withdrawAUSD(uint256 amount) external {
        require(amount > 0, "Amount must be > 0");
        _updateReward(msg.sender);

        uint256 totalWithdrawable = getWithdrawableAmount(msg.sender);
        require(amount <= totalWithdrawable, "Exceeds available balance");

        uint256 remaining = amount;
        // Iterate over epochs 1 to currentEpoch.
        for (uint256 e = 1; e <= currentEpoch && remaining > 0; e++) {
            uint256 userDep = userEpochDeposits[msg.sender][e];
            if (userDep > 0) {
                Epoch storage ep = epochs[e];
                // The user's withdrawable amount from epoch e is proportional:
                uint256 withdrawableFromEpoch = (userDep * ep.freeLiquidity) / ep.totalDeposits;
                if (withdrawableFromEpoch > 0) {
                    uint256 toWithdraw = withdrawableFromEpoch <= remaining ? withdrawableFromEpoch : remaining;
                    // Determine what fraction of the user's deposit is used for this withdrawal.
                    uint256 fraction = (toWithdraw * 1e18) / withdrawableFromEpoch; // scaled fraction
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
        require(ausdToken.transfer(msg.sender, amount), "AUSD transfer failed");
        emit LiquidityWithdrawn(msg.sender, amount);
    }

    /// @notice Returns the total amount that a provider can withdraw (aggregated over all epochs).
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

    // ─────────────────────────────
    // Reward Distribution (Unchanged)
    // ─────────────────────────────
    function _updateRewardPerToken() internal {
        uint256 totalDeposits = totalDeposited();
        if (totalDeposits == 0) {
            lastUpdateTime = block.timestamp;
            return;
        }
        uint256 timeDiff = block.timestamp - lastUpdateTime;
        uint256 releaseAmount = (totalAccumulatedFees * liquidityProviderReleaseRatePerDay * timeDiff) / (1e18 * 1 days);
        if (releaseAmount > totalAccumulatedFees) {
            releaseAmount = totalAccumulatedFees;
        }
        rewardPerTokenStored += (releaseAmount * 1e18) / totalDeposits;
        totalAccumulatedFees -= releaseAmount;
        lastUpdateTime = block.timestamp;
    }

    /// @notice Returns the sum of free liquidity across all epochs.
    function totalDeposited() public view returns (uint256 sum) {
        for (uint256 e = 1; e <= currentEpoch; e++) {
            Epoch memory ep = epochs[e];
            sum += ep.freeLiquidity;
        }
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 totalDeposits = totalDeposited();
        if (totalDeposits == 0) return rewardPerTokenStored;
        uint256 timeDiff = block.timestamp - lastUpdateTime;
        uint256 releaseAmount = (totalAccumulatedFees * liquidityProviderReleaseRatePerDay * timeDiff) / (1e18 * 1 days);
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
        // For simplicity, we update the snapshot using the total deposits across epochs.
        uint256 totalUserDeposits = 0;
        for (uint256 e = 1; e <= currentEpoch; e++) {
            totalUserDeposits += userEpochDeposits[account][e];
        }
        userRewardPerTokenPaid[account] = rewardPerTokenStored;
        userLastUpdateTime[account] = block.timestamp;
    }

    function claimLiquidityProviderRewards() external {
        _updateReward(msg.sender);
        uint256 rewardAUSD = rewards[msg.sender];
        require(rewardAUSD > 0, "No rewards to claim");
        rewards[msg.sender] = 0;
        uint256 ethPrice = ethPriceOracle.getPrice();
        uint256 rewardETH = (rewardAUSD * 1e18) / ethPrice;
        require(address(this).balance >= rewardETH, "Not enough ETH for rewards");
        (bool sent, ) = payable(msg.sender).call{value: rewardETH}("");
        require(sent, "ETH reward transfer failed");
        emit RewardClaimed(msg.sender, rewardETH);
    }

    /// @notice Returns the total AUSD liquidity held by the pool (as per the AUSD token balance).
    function getTotalLiquidity() public view returns (uint256) {
        return ausdToken.balanceOf(address(this));
    }

    // ─────────────────────────────
    // Coverage Claim & Epoch Closing
    // ─────────────────────────────
    /**
     * @notice Coverage payout function.
     * When a coverage claim is made (via CEthSwap), this function applies the claim to the current epoch,
     * closing it and reducing its free liquidity. A new epoch is then started for future deposits.
     * @param to The address of the claimant.
     * @param ausdAmount The amount of AUSD to pay out.
     */
    function payOutCoverage(address to, uint256 ausdAmount) external onlyCEthSwap {
        // Close the current epoch.
        Epoch storage ep = epochs[currentEpoch];
        require(!ep.closed, "Current epoch already closed");
        if (ausdAmount >= ep.freeLiquidity) {
            ep.freeLiquidity = 0;
        } else {
            ep.freeLiquidity -= ausdAmount;
        }
        ep.closed = true;
        emit EpochClosed(currentEpoch, ep.freeLiquidity);

        // Start a new epoch for new deposits.
        currentEpoch++;
        epochs[currentEpoch] = Epoch({
            totalDeposits: 0,
            freeLiquidity: 0,
            closed: false
        });

        // Transfer the payout.
        require(ausdToken.balanceOf(address(this)) >= ausdAmount, "Not enough AUSD for payout");
        bool sent = ausdToken.transfer(to, ausdAmount);
        require(sent, "AUSD transfer failed");
        emit CoveragePayout(to, ausdAmount, 0);
    }

    function transferOwnership(address newOwner) external onlyOwner {
    require(newOwner != address(0), "New owner cannot be the zero address");
    owner = newOwner;
}


    // ─────────────────────────────
    // Storage gap for upgradeability.
    // ─────────────────────────────
    uint256[50] private __gap;
}
