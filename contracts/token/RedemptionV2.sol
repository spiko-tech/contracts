// SPDX-License-Identifier: MIT

pragma solidity ^0.8.27;

import { IAuthority } from "@openzeppelin/contracts/access/manager/IAuthority.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";
import { IERC1363Receiver } from "@openzeppelin/contracts/interfaces/IERC1363Receiver.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { EnumerableSet } from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import { Multicall } from "@openzeppelin/contracts/utils/Multicall.sol";
import { Oracle } from "../oracle/Oracle.sol";
import { PermissionManaged } from "../permissions/PermissionManaged.sol";
import { Token } from "./Token.sol";

/**
 * @dev Redemption contract, superset of {Redemption}: every V1 function, event, getter and revert string is kept, so
 * the backend and {InstantRedemption} can target V2 unchanged.
 *
 * On top of V1, a redemption can opt into a receipt by sending `abi.encode(output, salt, true)` as `data`. The redeemer
 * then holds receiptTokens (a plain {Token}, one per input/output pair, whose allowlist restricts holders to the
 * borrower, the Morpho market and liquidators) and the fund proceeds are paid on-chain to this contract, then claimed:
 * - owner path ({claim}): the order owner burns the order's remaining receiptTokens and gets the remaining proceeds;
 * - bearer path ({claimAtReceiptNav}): any holder burns receiptTokens against a funded order at {receiptNav}.
 *
 * Accounting invariants, per pair:
 * - receiptToken supply = sum over unclaimed receipt orders of `minted - redeemedByBearers`;
 * - for each order, `paidToBearers <= proceeds`, and {claim} pays exactly `proceeds - paidToBearers`;
 * - `reserved[output]` = output owed by funded batches and not yet paid, checked against the balance at funding.
 *
 * receiptTokens are fungible per pair: a bearer can burn tokens minted by any order against any funded order. If the
 * NAV falls below the receipt price, the orders whose proceeds are short end up claimed last. Ops should cut
 * {receiptNav} before {markFunded} in that case.
 *
 * This contract needs the `burn` permission on every input token, and `mint` and `burn` on every receiptToken.
 */
/// @custom:security-contact security@spiko.tech
contract RedemptionV2 is IERC1363Receiver, Initializable, PermissionManaged, UUPSUpgradeable, Multicall {
    using EnumerableSet for EnumerableSet.AddressSet;
    using Math for uint256;
    using SafeCast for *;
    using SafeERC20 for IERC20;

    enum Status {
        NULL,
        PENDING,
        EXECUTED,
        CANCELED,
        CLAIMED // V2: receipt order paid out through {claim}
    }

    struct Details {
        Status status;
        uint48 deadline;
    }

    struct Receipt {
        uint104 minted; // receiptTokens minted at initiation, 0 for a V1-style order
        uint104 redeemedByBearers; // receiptTokens burned through {claimAtReceiptNav}
        uint48 navDate; // oracle timepoint of the NAV used at execution
        uint104 proceeds; // output owed for the order, set at execution
        uint104 paidToBearers; // output paid through {claimAtReceiptNav}
    }

    struct ReceiptConfig {
        Token receiptToken; // address(0): receipts not configured for the pair
        uint96 receiptNav; // output paid per receiptToken by {claimAtReceiptNav}, 18 decimals
        Oracle oracle; // input NAV, quoted in the output currency
        uint8 outputDecimals;
        uint8 scaleDecimals; // input decimals + oracle decimals
    }

    struct Batch {
        uint208 proceeds; // sum of the proceeds of the receipt orders executed at this NAV date
        uint48 fundedAt; // 0 until {markFunded}
    }

    uint48 public constant MAX_DELAY = 14 days;
    /// @dev Bearers can claim an order only this long after its batch is funded, so the owner can claim it first.
    uint48 public constant OWNER_CLAIM_PERIOD = 1 days;
    uint256 private constant NAV_UNIT = 1e18;

    mapping(bytes32 => Details) public details;
    mapping(IERC20 => uint256) public minimum;
    mapping(IERC20 => EnumerableSet.AddressSet) private _outputs;

    mapping(bytes32 id => Receipt) private _receipts;
    mapping(IERC20 input => mapping(address output => ReceiptConfig)) private _receiptConfigs;
    mapping(IERC20 input => mapping(address output => mapping(uint48 navDate => Batch))) public batches;
    mapping(address output => uint256) public reserved; // output held for funded batches and not yet claimed

    event RedemptionInitiated(
        bytes32 indexed id,
        address indexed user,
        IERC20 indexed input,
        address output,
        uint256 inputValue,
        bytes32 salt
    );
    event RedemptionExecuted(bytes32 indexed id, bytes data);
    event RedemptionCanceled(bytes32 indexed id);
    event EnableOutput(IERC20 indexed input, address output, bool enable);
    event MinimumUpdated(IERC20 indexed input, uint256 amount);
    event ReceiptMinted(bytes32 indexed id, address indexed user, uint256 amount);
    event ReceiptConfigUpdated(IERC20 indexed input, address indexed output, Token receiptToken, Oracle oracle);
    event ReceiptNavCut(IERC20 indexed input, address indexed output, uint256 receiptNav);
    event BatchFunded(IERC20 indexed input, address indexed output, uint48 indexed navDate, uint256 proceeds);
    event RedemptionClaimed(bytes32 indexed id, address indexed bearer, uint256 burned, uint256 paid);

    error ReceiptsDisabled(IERC20 input, address output);
    error ReceiptTokenLocked(IERC20 input, address output, Token receiptToken);
    error ReceiptTooSmall();
    error InvalidReceiptNav(uint256 receiptNav);
    error BatchAlreadyFunded(IERC20 input, address output, uint48 navDate);
    error BatchNotFunded(IERC20 input, address output, uint48 navDate);
    error EmptyBatch(IERC20 input, address output, uint48 navDate);
    error InsufficientFunds(address output, uint256 balance, uint256 required);
    error ReceiptAmountExceeded(bytes32 id, uint256 amount, uint256 available);
    error ZeroPayout(bytes32 id);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IAuthority _authority) PermissionManaged(_authority) {
        _disableInitializers();
    }

    /****************************************************************************************************************
     *                                                   Getters                                                    *
     ****************************************************************************************************************/
    function outputsFor(IERC20 input) external view returns (address[] memory) {
        return _outputs[input].values();
    }

    function hashRedemptionId(
        address user,
        IERC20 input,
        address output,
        uint256 inputValue,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(user, input, output, inputValue, salt));
    }

    function receipts(bytes32 id) external view returns (Receipt memory) {
        return _receipts[id];
    }

    function receiptConfig(IERC20 input, address output) external view returns (ReceiptConfig memory) {
        return _receiptConfigs[input][output];
    }

    /// @dev Price feed for the Morpho oracle adapter.
    function receiptNav(IERC20 input, address output) external view returns (uint256) {
        return _receiptConfigs[input][output].receiptNav;
    }

    /****************************************************************************************************************
     *                                            Redemption operations                                             *
     ****************************************************************************************************************/
    /// @dev `data` is `abi.encode(output, salt)` as in V1, or `abi.encode(output, salt, true)` to request a receipt.
    function onTransferReceived(
        address user,
        address /* from */,
        uint256 value,
        bytes calldata data
    ) external returns (bytes4) {
        IERC20 input = IERC20(msg.sender);
        (address output, bytes32 salt) = abi.decode(data, (address, bytes32));

        require(_outputs[input].contains(output), "Input/Output pair is not authorized");
        require(minimum[input] <= value, "Minimum redemption amount  not reached");

        bytes32 id = hashRedemptionId(user, input, output, value, salt);
        require(details[id].status == Status.NULL, "ID already used");

        details[id] = Details({ status: Status.PENDING, deadline: block.timestamp.toUint48() + MAX_DELAY });
        emit RedemptionInitiated(id, user, input, output, value, salt);

        if (data.length > 64 && abi.decode(data[64:], (bool))) _mintReceipt(id, user, input, output, value);

        return IERC1363Receiver.onTransferReceived.selector;
    }

    /// @dev Receipt orders also record their proceeds at the latest NAV of the pair oracle (NAV D), and stay executable
    /// after the deadline since their receiptTokens may not be available to {cancelRedemption}.
    function executeRedemption(
        address user,
        Token input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        bytes calldata data
    ) external restricted {
        bytes32 id = hashRedemptionId(user, input, output, inputValue, salt);

        Details storage order = details[id];
        Receipt storage receipt = _receipts[id];
        bool withReceipt = receipt.minted != 0;
        require(order.status == Status.PENDING, "Operation is not pending");
        // receipt orders cannot be canceled once their receiptTokens circulate, so they stay executable
        require(withReceipt || order.deadline > block.timestamp, "Deadline passed");
        order.status = Status.EXECUTED;

        if (withReceipt) _recordProceeds(receipt, input, output, inputValue);

        input.burn(address(this), inputValue);

        emit RedemptionExecuted(id, data);
    }

    /**
     * @dev Receipt orders burn the receiptTokens from `user`, so they must be out of the Morpho market first.
     */
    function cancelRedemption(address user, Token input, address output, uint256 inputValue, bytes32 salt) external {
        bytes32 id = hashRedemptionId(user, input, output, inputValue, salt);

        Details storage order = details[id];
        require(order.status == Status.PENDING, "Operation is not pending");
        require(order.deadline <= block.timestamp, "Deadline not passed");
        order.status = Status.CANCELED;

        uint256 minted = _receipts[id].minted;
        if (minted != 0) _receiptConfigs[input][output].receiptToken.burn(user, minted);

        IERC20(input).safeTransfer(user, inputValue);

        emit RedemptionCanceled(id);
    }

    /// @dev Owner path. Burns the order's remaining receiptTokens from the caller and pays it the remaining proceeds.
    function claim(Token input, address output, uint256 inputValue, bytes32 salt) external returns (uint256 paid) {
        bytes32 id = hashRedemptionId(msg.sender, input, output, inputValue, salt);
        Receipt memory receipt = _receipts[id];
        _checkClaimable(id, input, output, receipt.navDate, 0);

        details[id].status = Status.CLAIMED;
        uint256 burned = receipt.minted - receipt.redeemedByBearers;
        paid = receipt.proceeds - receipt.paidToBearers;

        _settle(input, output, burned, paid);
        emit RedemptionClaimed(id, msg.sender, burned, paid);
    }

    /// @dev Bearer path, open {OWNER_CLAIM_PERIOD} after funding. Burns `amount` receiptTokens from the caller and pays
    /// it `amount x receiptNav`, capped at the order's remaining proceeds. The order stays open for its owner.
    function claimAtReceiptNav(
        address user,
        Token input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        uint256 amount
    ) external returns (uint256 paid) {
        return _claimAtReceiptNav(hashRedemptionId(user, input, output, inputValue, salt), input, output, amount);
    }

    /****************************************************************************************************************
     *                                             Operator operations                                              *
     ****************************************************************************************************************/
    /// @dev OPERATOR: the proceeds of `navDate` are in this contract. Opens {claim} and {claimAtReceiptNav}.
    function markFunded(IERC20 input, address output, uint48 navDate) external restricted {
        Batch storage batch = batches[input][output][navDate];
        (uint256 proceeds, uint48 fundedAt) = (batch.proceeds, batch.fundedAt);
        require(fundedAt == 0, BatchAlreadyFunded(input, output, navDate));
        require(proceeds != 0, EmptyBatch(input, output, navDate));
        batch.fundedAt = block.timestamp.toUint48();

        uint256 required = reserved[output] + proceeds;
        uint256 balance = IERC20(output).balanceOf(address(this));
        require(balance >= required, InsufficientFunds(output, balance, required));
        reserved[output] = required;

        emit BatchFunded(input, output, navDate, proceeds);
    }

    /// @dev OPERATOR: lower the receipt price. `newNav` must be positive and not above the current one.
    function cutReceiptNav(IERC20 input, address output, uint256 newNav) external restricted {
        ReceiptConfig storage config = _receiptConfigs[input][output];
        require(newNav != 0 && newNav <= config.receiptNav, InvalidReceiptNav(newNav));
        config.receiptNav = uint96(newNav); // fits: bounded by the current uint96 value

        emit ReceiptNavCut(input, output, newNav);
    }

    /****************************************************************************************************************
     *                                               Admin operations                                               *
     ****************************************************************************************************************/
    function registerOutput(IERC20 input, address output, bool enable) external restricted {
        if (enable) {
            _outputs[input].add(output);
        } else {
            _outputs[input].remove(output);
        }

        emit EnableOutput(input, output, enable);
    }

    function setMinimum(IERC20 input, uint256 amount) external restricted {
        minimum[input] = amount;

        emit MinimumUpdated(input, amount);
    }

    /**
     * @dev The receiptToken of a pair is set once, so that open orders can always be claimed and canceled. The oracle
     * can be replaced. New receipt orders on a pair stop when its output is unregistered.
     */
    function setReceiptConfig(IERC20 input, address output, Token receiptToken, Oracle oracle) external restricted {
        ReceiptConfig storage config = _receiptConfigs[input][output];
        Token current = config.receiptToken;
        require(
            address(receiptToken) != address(0) && (address(current) == address(0) || current == receiptToken),
            ReceiptTokenLocked(input, output, current)
        );

        if (address(current) == address(0)) (config.receiptToken, config.receiptNav) = (receiptToken, uint96(NAV_UNIT));
        config.oracle = oracle;
        config.outputDecimals = IERC20Metadata(output).decimals();
        config.scaleDecimals = IERC20Metadata(address(input)).decimals() + oracle.decimals();

        emit ReceiptConfigUpdated(input, output, receiptToken, oracle);
    }

    /**
     * @dev ADMIN: recover tokens above what funded batches owe, e.g. overfunding or rounding dust.
     */
    function withdraw(IERC20 token, address to, uint256 amount) external restricted {
        uint256 available = token.balanceOf(address(this)) - reserved[address(token)];
        require(amount <= available, InsufficientFunds(address(token), available, amount));
        token.safeTransfer(to, amount);
    }

    /****************************************************************************************************************
     *                                                   Internal                                                   *
     ****************************************************************************************************************/
    /**
     * @dev Mints `value` at the latest NAV, divided by the receipt price, so the receiptTokens are worth the estimated
     * proceeds at {receiptNav}.
     */
    function _mintReceipt(bytes32 id, address user, IERC20 input, address output, uint256 value) private {
        ReceiptConfig memory config = _receiptConfigs[input][output];
        require(address(config.receiptToken) != address(0), ReceiptsDisabled(input, output));

        uint256 estimate = _toOutput(
            value,
            config.oracle.getLatestPrice().toUint256(),
            config.outputDecimals,
            config.scaleDecimals
        );
        uint256 minted = estimate.mulDiv(NAV_UNIT, config.receiptNav);
        require(minted != 0, ReceiptTooSmall());

        _receipts[id].minted = minted.toUint104();
        config.receiptToken.mint(user, minted);

        emit ReceiptMinted(id, user, minted);
    }

    /**
     * @dev Books the order's proceeds at the latest NAV (NAV D) into the batch of that NAV date.
     */
    function _recordProceeds(Receipt storage receipt, IERC20 input, address output, uint256 inputValue) private {
        ReceiptConfig storage config = _receiptConfigs[input][output];
        (, int256 price, , uint256 updatedAt, ) = config.oracle.latestRoundData();
        uint48 navDate = updatedAt.toUint48();

        Batch storage batch = batches[input][output][navDate];
        require(batch.fundedAt == 0, BatchAlreadyFunded(input, output, navDate));

        uint256 proceeds = _toOutput(inputValue, price.toUint256(), config.outputDecimals, config.scaleDecimals);
        batch.proceeds += proceeds.toUint208();
        (receipt.navDate, receipt.proceeds) = (navDate, proceeds.toUint104());
    }

    function _claimAtReceiptNav(
        bytes32 id,
        IERC20 input,
        address output,
        uint256 amount
    ) private returns (uint256 paid) {
        Receipt memory receipt = _receipts[id];
        _checkClaimable(id, input, output, receipt.navDate, OWNER_CLAIM_PERIOD);

        uint256 available = receipt.minted - receipt.redeemedByBearers;
        require(amount <= available, ReceiptAmountExceeded(id, amount, available));

        paid = Math.min(
            amount.mulDiv(_receiptConfigs[input][output].receiptNav, NAV_UNIT),
            receipt.proceeds - receipt.paidToBearers
        );
        require(paid != 0, ZeroPayout(id));

        Receipt storage stored = _receipts[id];
        (stored.redeemedByBearers, stored.paidToBearers) = (
            (receipt.redeemedByBearers + amount).toUint104(),
            (receipt.paidToBearers + paid).toUint104()
        );

        _settle(input, output, amount, paid);
        emit RedemptionClaimed(id, msg.sender, amount, paid);
    }

    function _checkClaimable(bytes32 id, IERC20 input, address output, uint48 navDate, uint256 delay) private view {
        require(details[id].status == Status.EXECUTED, "Operation is not executed");
        uint256 fundedAt = batches[input][output][navDate].fundedAt;
        require(fundedAt != 0 && fundedAt + delay <= block.timestamp, BatchNotFunded(input, output, navDate));
    }

    function _settle(IERC20 input, address output, uint256 burned, uint256 paid) private {
        reserved[output] -= paid;
        _receiptConfigs[input][output].receiptToken.burn(msg.sender, burned);
        IERC20(output).safeTransfer(msg.sender, paid);
    }

    function _toOutput(
        uint256 value,
        uint256 price,
        uint8 outputDecimals,
        uint8 scaleDecimals
    ) private pure returns (uint256) {
        return value.mulDiv(price * uint256(10) ** outputDecimals, uint256(10) ** scaleDecimals);
    }

    /****************************************************************************************************************
     *                                                 UUPS upgrade                                                 *
     ****************************************************************************************************************/
    function _authorizeUpgrade(address) internal view override {
        _checkRestricted(UUPSUpgradeable.upgradeToAndCall.selector);
    }
}
