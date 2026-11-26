// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title SubscriptionManager
 * @notice Pull-based recurring payments in any ERC-20 ("on-chain").
 *
 * Flow
 *  1. Merchant calls createPlan(token, price, interval).
 *  2. Subscriber approves this contract for (price * cycles) and calls subscribe(planId).
 *     The first period is charged immediately.
 *  3. Anyone (keeper bot, merchant, subscriber) calls charge()/chargeBatch() once a
 *     subscription is due. Funds move subscriber -> merchant (+ protocol fee) directly;
 *     this contract never holds user funds.
 *  4. Subscriber can cancel any time. Access remains until the paid period ends.
 *
 * Safety properties
 *  - Plan price/interval/token are IMMUTABLE after creation, so a merchant can never
 *    raise the price on an existing subscriber. Merchants can only deactivate a plan.
 *  - The subscriber's allowance is the hard spending cap.
 *  - Failed pulls (no balance/allowance) don't revert keepers; after MAX_FAILED_CHARGES
 *    the subscription is auto-cancelled.
 *  - Not compatible with fee-on-transfer / rebasing tokens.
 */
contract SubscriptionManager is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Active,
        Cancelled
    }

    struct Plan {
        address merchant;
        IERC20 token;
        uint128 price; // in token's smallest unit
        uint32 interval; // seconds
        bool active; // accepting new subs / renewals
    }

    struct Subscription {
        address subscriber;
        uint64 planId;
        uint64 paidUntil; // access valid until; also the next-charge time
        uint8 failedCharges;
        Status status;
    }

    uint16 public constant MAX_FEE_BPS = 500; // 5% hard cap
    uint8 public constant MAX_FAILED_CHARGES = 3;
    uint32 public constant MIN_INTERVAL = 1 hours;

    uint16 public feeBps;
    address public feeRecipient;

    uint256 public nextPlanId = 1;
    uint256 public nextSubscriptionId = 1;

    mapping(uint256 => Plan) public plans;
    mapping(uint256 => Subscription) public subscriptions;
    // subscriber => planId => most recent subscription id
    mapping(address => mapping(uint256 => uint256)) public latestSubscription;

    event PlanCreated(
        uint256 indexed planId, address indexed merchant, address indexed token, uint256 price, uint32 interval
    );
    event PlanStatusChanged(uint256 indexed planId, bool active);
    event Subscribed(uint256 indexed subId, uint256 indexed planId, address indexed subscriber);
    event Charged(uint256 indexed subId, uint256 amount, uint256 fee, uint64 paidUntil);
    event ChargeFailed(uint256 indexed subId, uint8 failedCharges);
    event Cancelled(uint256 indexed subId, address indexed by);
    event FeeUpdated(uint16 feeBps, address feeRecipient);

    error InvalidParams();
    error PlanInactive();
    error AlreadySubscribed();
    error NotAuthorized();
    error NotActive();
    error PaymentFailed();

    constructor(address owner_, address feeRecipient_, uint16 feeBps_) Ownable(owner_) {
        _setFee(feeBps_, feeRecipient_);
    }

    /*//////////////////////////////////////////////////////////////
                                MARCHENT
    //////////////////////////////////////////////////////////////*/

    function createPlan(IERC20 token, uint128 price, uint32 interval) external returns (uint256 planId) {
        if (address(token).code.length == 0 || price == 0 || interval < MIN_INTERVAL) revert InvalidParams();
        planId = nextPlanId++;
        plans[planId] = Plan(msg.sender, token, price, interval, true);
        emit PlanCreated(planId, msg.sender, address(token), price, interval);
    }

    function setPlanActive(uint256 planId, bool active) external {
        Plan storage p = plans[planId];
        if (p.merchant != msg.sender) revert NotAuthorized();
        p.active = active;
        emit PlanStatusChanged(planId, active);
    }

    /*//////////////////////////////////////////////////////////////
                               SUBSCRIBER
    //////////////////////////////////////////////////////////////*/
    /// @notice Subscribe and pay the first period immediately. Requires prior approve().
    function subscribe(uint256 planId) external whenNotPaused nonReentrant returns (uint256 subId) {
        Plan memory p = plans[planId];
        if (p.merchant == address(0)) revert InvalidParams();
        if (!p.active) revert PlanInactive();

        uint256 latest = latestSubscription[msg.sender][planId];
        if (latest != 0 && subscriptions[latest].status == Status.Active) revert AlreadySubscribed();

        subId = nextSubscriptionId++;
        latestSubscription[msg.sender][planId] = subId;
        subscriptions[subId] = Subscription({
            subscriber: msg.sender,
            planId: uint64(planId),
            paidUntil: uint64(block.timestamp),
            failedCharges: 0,
            status: Status.Active
        });
        emit Subscribed(subId, planId, msg.sender);

        // first payment must succeed or the whole subscribe reverts
        if (!_collect(subId, p)) revert PaymentFailed();
    }

    /// @notice Stop future charges. Access continues until paidUntil.
    function cancel(uint256 subId) external {
        Subscription storage s = subscriptions[subId];
        if (s.status != Status.Active) revert NotActive();
        if (msg.sender != s.subscriber && msg.sender != plans[s.planId].merchant) revert NotAuthorized();
        s.status = Status.Cancelled;
        emit Cancelled(subId, msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                                KEEPERS
    //////////////////////////////////////////////////////////////*/
    /// @notice Charge one due subscription. Permissionless.
    function charge(uint256 subId) external whenNotPaused nonReentrant {
        if (!_charge(subId)) revert NotActive();
    }

    /// @notice Charge many; skips anything not due. Permissionless.
    function chargeBatch(uint256[] calldata subIds) external whenNotPaused nonReentrant {
        for (uint256 i; i < subIds.length; ++i) {
            _charge(subIds[i]);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function isDue(uint256 subId) public view returns (bool) {
        Subscription storage s = subscriptions[subId];
        return s.status == Status.Active && block.timestamp >= s.paidUntil;
    }

    /// @notice Has this subscriber paid for access to this plan right now?
    function hasAccess(address subscriber, uint256 planId) external view returns (bool) {
        uint256 id = latestSubscription[subscriber][planId];
        return id != 0 && subscriptions[id].paidUntil > block.timestamp;
    }

    /// @notice True if the subscriber's allowance + balance cover the next charge.
    function canAffordNext(uint256 subId) external view returns (bool) {
        Subscription storage s = subscriptions[subId];
        Plan storage p = plans[s.planId];
        return p.token.allowance(s.subscriber, address(this)) >= p.price && p.token.balanceOf(s.subscriber) >= p.price;
    }

    /*//////////////////////////////////////////////////////////////
                                 ADMIN
    //////////////////////////////////////////////////////////////*/

    function setFee(uint16 feeBps_, address feeRecipient_) external onlyOwner {
        _setFee(feeBps_, feeRecipient_);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _charge(uint256 subId) internal returns (bool processed) {
        if (!isDue(subId)) return false;
        Subscription storage s = subscriptions[subId];
        Plan memory p = plans[s.planId];

        if (!p.active) {
            // merchant shut the plan down: let it lapse
            s.status = Status.Cancelled;
            emit Cancelled(subId, address(this));
            return true;
        }

        if (!_collect(subId, p)) {
            if (++s.failedCharges >= MAX_FAILED_CHARGES) {
                s.status = Status.Cancelled;
                emit Cancelled(subId, address(this));
            }
            emit ChargeFailed(subId, s.failedCharges);
        }
        return true;
    }

    /// @dev Pulls one period's payment. Returns false (no revert) if the pull fails.
    function _collect(uint256 subId, Plan memory p) internal returns (bool) {
        Subscription storage s = subscriptions[subId];
        uint256 fee = (uint256(p.price) * feeBps) / 10_000;
        uint256 net = p.price - fee;

        if (!_tryTransferFrom(p.token, s.subscriber, p.merchant, net)) return false;
        if (fee != 0) p.token.safeTransferFrom(s.subscriber, feeRecipient, fee); // reverts whole tx if it fails

        uint64 start = s.paidUntil > block.timestamp ? s.paidUntil : uint64(block.timestamp);
        s.paidUntil = start + p.interval;
        s.failedCharges = 0;
        emit Charged(subId, p.price, fee, s.paidUntil);
        return true;
    }

    /// @dev Handles tokens that return nothing (USDT-style) and never reverts the caller.
    function _tryTransferFrom(IERC20 token, address from, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory ret) = address(token).call(abi.encodeCall(IERC20.transferFrom, (from, to, amount)));
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }

    function _setFee(uint16 feeBps_, address feeRecipient_) private {
        if (feeBps_ > MAX_FEE_BPS || feeRecipient_ == address(0)) revert InvalidParams();
        feeBps = feeBps_;
        feeRecipient = feeRecipient_;
        emit FeeUpdated(feeBps_, feeRecipient_);
    }
}
