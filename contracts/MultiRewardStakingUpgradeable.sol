// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

// Import OpenZeppelin Upgradeable contracts.
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract MultiRewardStakingUpgradeable is Initializable, OwnableUpgradeable {
    IERC20 public agioToken;
    IERC20 public cAgioToken;
    
    // *** IMPORTANT: Preserve existing state variables ***
    // Previous version had a single cEthSwap address. Do not remove or change its type.
    address public cEthSwap; // (Deprecated – use authorizedSwaps for new coverage contracts)
    
    // New variable(s) added after the existing ones:
    mapping(address => bool) public authorizedSwaps;
    
    // Penalty fee variables (in basis points, where 10000 = 100%)
    uint256 public penaltyFee15; // penalty if unstaked before 15 days
    uint256 public penaltyFee30; // penalty if unstaked before 30 days
    uint256 public penaltyFee60; // penalty if unstaked before 60 days
    // Address to which penalty fees are sent
    address public penaltyRecipient;

    enum TokenType { AGIO, CAGIO }
    
    struct IndividualStake {
        uint256 amount;
        uint256 startTime;
        TokenType tokenType;
    }
    
    struct StakeInfo {
        IndividualStake[] individualStakes;
    }
    
    // Mapping for user stakes.
    mapping(address => StakeInfo) private userStakeInfo;
    uint256 public totalAgioStaked;
    uint256 public totalCAgioStaked;

    // Reward info for each reward token.
    struct RewardInfo {
        uint256 rewardPerTokenStored; // cumulative reward per token, scaled by 1e18
        uint256 lastUpdateTime;
    }
    
    // Cumulative per-token reward data.
    mapping(address => RewardInfo) public rewardData;
    // Reward buffer for each token.
    mapping(address => uint256) public rewardBuffer;
    
    // Per-user reward accounting.
    mapping(address => mapping(address => uint256)) public userRewardPerTokenPaid;
    mapping(address => mapping(address => uint256)) public rewards;
    address[] public rewardTokens;
    
    // Fixed release rate for rewards (scaled by 1e18), e.g., 1e17 = 10% per day.
    uint256 public liquidityProviderReleaseRatePerDay;
    
    // Whitelist for allowed reward tokens.
    mapping(address => bool) public rewardWhitelist;

    // ========== EVENTS ==========
    event Staked(address indexed user, uint256 amount, TokenType tokenType);
    event Unstaked(address indexed user, uint256 grossAmount, TokenType tokenType);
    event RewardClaimed(address indexed user, address rewardToken, uint256 rewardAmount);
    event RewardsDistributed(address indexed rewardToken, uint256 rewardAmount);
    event RewardTokenAdded(address rewardToken);
    event RewardDeposited(address indexed rewardToken, uint256 amount);
    event AuthorizedSwapSet(address swap, bool allowed);

    // ========== MODIFIERS ==========
    // (If needed, you can also add a modifier for functions that only authorized swaps can call.)
    modifier onlyAuthorizedSwap() {
        require(authorizedSwaps[msg.sender], "Not an authorized swap contract");
        _;
    }
    
    // ========== INITIALIZER ==========
    function initialize(address _agioToken, address _cAgioToken) public initializer {
        __Ownable_init();  // No argument required.
        agioToken = IERC20(_agioToken);
        cAgioToken = IERC20(_cAgioToken);
        liquidityProviderReleaseRatePerDay = 1e17;
        // Note: Do not reinitialize cEthSwap if it existed in the previous version.
    }

    // ========== OWNER FUNCTIONS ==========
    // Instead of a single swap address, the owner can add or remove authorized swap contracts.
    function setAuthorizedSwap(address swap, bool allowed) external onlyOwner {
        authorizedSwaps[swap] = allowed;
        emit AuthorizedSwapSet(swap, allowed);
    }
    
    // Set or update the whitelist status for a reward token.
    function setRewardWhitelist(address token, bool allowed) external onlyOwner {
        rewardWhitelist[token] = allowed;
    }
    
    // Adjust the daily release rate.
    function setReleaseRate(uint256 newRate) external onlyOwner {
        liquidityProviderReleaseRatePerDay = newRate;
    }
    
    // Set the penalty recipient address.
    function setPenaltyRecipient(address _penaltyRecipient) external onlyOwner {
        penaltyRecipient = _penaltyRecipient;
    }
    
    // Set penalty fee rates (in basis points).
    function setPenaltyFees(uint256 fee15, uint256 fee30, uint256 fee60) external onlyOwner {
        penaltyFee15 = fee15;
        penaltyFee30 = fee30;
        penaltyFee60 = fee60;
    }

    // ========== STAKING FUNCTIONS ==========
    // Stake tokens.
    function stake(uint256 amount, TokenType tokenType) external {
        require(amount > 0, "Amount must be > 0");
        _updateReward(msg.sender);
        if (tokenType == TokenType.AGIO) {
            require(agioToken.transferFrom(msg.sender, address(this), amount), "AGIO transfer failed");
            totalAgioStaked += amount;
        } else {
            require(cAgioToken.transferFrom(msg.sender, address(this), amount), "cAGIO transfer failed");
            totalCAgioStaked += amount;
        }
        userStakeInfo[msg.sender].individualStakes.push(
            IndividualStake({
                amount: amount,
                startTime: block.timestamp,
                tokenType: tokenType
            })
        );
        emit Staked(msg.sender, amount, tokenType);
    }
    
    // Unstake tokens with an early-unstake penalty if applicable.
    function unstake(uint256 amount, TokenType tokenType) external {
        _updateReward(msg.sender);
        uint256 remaining = amount;
        uint256 totalPenalty = 0;
        IndividualStake[] storage stakesArray = userStakeInfo[msg.sender].individualStakes;
        uint256 i = 0;
        while (i < stakesArray.length && remaining > 0) {
            if (stakesArray[i].tokenType == tokenType) {
                uint256 stakeAmount = stakesArray[i].amount;
                uint256 stakedTime = block.timestamp - stakesArray[i].startTime;
                uint256 applicablePenaltyRate = 0;
                if (stakedTime < 15 days) {
                    applicablePenaltyRate = penaltyFee15;
                } else if (stakedTime < 30 days) {
                    applicablePenaltyRate = penaltyFee30;
                } else if (stakedTime < 60 days) {
                    applicablePenaltyRate = penaltyFee60;
                }
                if (stakeAmount <= remaining) {
                    remaining -= stakeAmount;
                    uint256 penalty = (stakeAmount * applicablePenaltyRate) / 10000;
                    totalPenalty += penalty;
                    stakesArray[i] = stakesArray[stakesArray.length - 1];
                    stakesArray.pop();
                } else {
                    uint256 portion = remaining;
                    stakesArray[i].amount = stakeAmount - portion;
                    remaining = 0;
                    uint256 penalty = (portion * applicablePenaltyRate) / 10000;
                    totalPenalty += penalty;
                }
            } else {
                i++;
            }
        }
        require(remaining == 0, "Not enough staked");
        
        if (tokenType == TokenType.AGIO) {
            totalAgioStaked -= amount;
        } else {
            totalCAgioStaked -= amount;
        }
        uint256 netAmount = amount - totalPenalty;
        if (tokenType == TokenType.AGIO) {
            require(agioToken.transfer(msg.sender, netAmount), "AGIO transfer failed");
            if (totalPenalty > 0) {
                require(agioToken.transfer(penaltyRecipient, totalPenalty), "Penalty transfer failed");
            }
        } else {
            require(cAgioToken.transfer(msg.sender, netAmount), "cAGIO transfer failed");
            if (totalPenalty > 0) {
                require(cAgioToken.transfer(penaltyRecipient, totalPenalty), "Penalty transfer failed");
            }
        }
        emit Unstaked(msg.sender, amount, tokenType);
    }
    
    // Returns the total staked amount (AGIO-equivalent).
    function totalStaked() public view returns (uint256) {
        return totalAgioStaked + totalCAgioStaked;
    }
    
    // Returns the total staked by an account (combined for both tokens).
    function totalStakedFor(address account) public view returns (uint256 totalAmount) {
        IndividualStake[] storage stakesArray = userStakeInfo[account].individualStakes;
        for (uint256 i = 0; i < stakesArray.length; i++) {
            totalAmount += stakesArray[i].amount;
        }
    }

    // ===== Separate Staked Balances =====
    function getUserStakedAgio(address account) external view returns (uint256 totalAgio) {
        IndividualStake[] storage stakesArray = userStakeInfo[account].individualStakes;
        for (uint256 i = 0; i < stakesArray.length; i++) {
            if (stakesArray[i].tokenType == TokenType.AGIO) {
                totalAgio += stakesArray[i].amount;
            }
        }
    }

    function getUserStakedCagio(address account) external view returns (uint256 totalCagio) {
        IndividualStake[] storage stakesArray = userStakeInfo[account].individualStakes;
        for (uint256 i = 0; i < stakesArray.length; i++) {
            if (stakesArray[i].tokenType == TokenType.CAGIO) {
                totalCagio += stakesArray[i].amount;
            }
        }
    }
    
    // ========== REWARD FUNCTIONS ==========
    function _updateRewardForToken(address rewardToken) internal {
        RewardInfo storage info = rewardData[rewardToken];
        uint256 total = totalStaked();
        if (total == 0) {
            info.lastUpdateTime = block.timestamp;
            return;
        }
        uint256 timeDiff = block.timestamp - info.lastUpdateTime;
        uint256 released = (rewardBuffer[rewardToken] * liquidityProviderReleaseRatePerDay * timeDiff) / (1e18 * 1 days);
        if (released > rewardBuffer[rewardToken]) {
            released = rewardBuffer[rewardToken];
        }
        info.rewardPerTokenStored += (released * 1e18) / total;
        rewardBuffer[rewardToken] -= released;
        info.lastUpdateTime = block.timestamp;
    }
    
    function _updateReward(address account) internal {
        for (uint256 i = 0; i < rewardTokens.length; i++) {
            address rToken = rewardTokens[i];
            _updateRewardForToken(rToken);
            if (account != address(0)) {
                uint256 _earned = ((totalStakedFor(account) * (rewardData[rToken].rewardPerTokenStored - userRewardPerTokenPaid[rToken][account])) / 1e18) + rewards[rToken][account];
                rewards[rToken][account] = _earned;
                userRewardPerTokenPaid[rToken][account] = rewardData[rToken].rewardPerTokenStored;
            }
        }
    }
    
    /**
     * @notice Deposit reward tokens into the reward buffer.
     * For ETH rewards, use address(0) and send ETH.
     * For ERC20 tokens, the caller must have approved this contract.
     */
    function depositReward(address rewardToken, uint256 amount) public payable {
        if (rewardToken != address(0) && rewardToken != 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE) {
            require(rewardWhitelist[rewardToken], "Token not whitelisted");
            require(IERC20(rewardToken).transferFrom(msg.sender, address(this), amount), "Token transfer failed");
        } else {
            require(msg.value == amount, "Incorrect ETH amount");
        }
        _updateRewardForToken(rewardToken);
        rewardBuffer[rewardToken] += amount;
        bool found = false;
        for (uint256 i = 0; i < rewardTokens.length; i++) {
            if (rewardTokens[i] == rewardToken) {
                found = true;
                break;
            }
        }
        if (!found) {
            rewardTokens.push(rewardToken);
            rewardData[rewardToken] = RewardInfo({
                rewardPerTokenStored: 0,
                lastUpdateTime: block.timestamp
            });
            emit RewardTokenAdded(rewardToken);
        }
        emit RewardDeposited(rewardToken, amount);
        emit RewardsDistributed(rewardToken, amount);
    }
    
    /**
     * @notice This function is for fee distribution from an authorized swap contract for ETH rewards.
     * It is callable only by an authorized swap contract.
     */
    function distributeRewards(uint256 rewardAmount) external payable onlyAuthorizedSwap {
        require(msg.value == rewardAmount, "Incorrect ETH amount");
        depositReward(address(0), rewardAmount);
    }
    
    /**
     * @notice Claim accrued rewards for a specific token.
     * For ETH rewards, pass address(0).
     */
    function claimRewards(address rewardToken) external {
        _updateReward(msg.sender);
        uint256 rewardAmount;
        if (rewardToken == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE) {
            rewardAmount = rewards[address(0)][msg.sender];
            rewards[address(0)][msg.sender] = 0;
            rewardToken = address(0);
        } else {
            rewardAmount = rewards[rewardToken][msg.sender];
            rewards[rewardToken][msg.sender] = 0;
        }
        require(rewardAmount > 0, "No rewards");
        if (rewardToken == address(0)) {
            (bool sent, ) = payable(msg.sender).call{value: rewardAmount}("");
            require(sent, "ETH transfer failed");
        } else {
            require(IERC20(rewardToken).transfer(msg.sender, rewardAmount), "Reward transfer failed");
        }
        emit RewardClaimed(msg.sender, rewardToken, rewardAmount);
    }
    
    // ========== STORAGE GAP ==========
    // Add a storage gap to allow future variables.
    uint256[50] private __gap;
}
