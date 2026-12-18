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
        CLAIMED
    }

    struct Details {
        Status status;
        uint48 deadline;
    }

    struct Receipt {
        uint128 minted;
        uint128 proceeds;
    }

    struct ReceiptConfig {
        Token receiptToken;
        uint96 receiptNav;
        Oracle oracle;
        uint16 cutBps;
        uint64 cutRound;
    }

    struct Pair {
        IERC20 input;
        address output;
    }

    uint48 public constant MAX_DELAY = 14 days;
    uint256 private constant NAV_UNIT = 1e18;

    mapping(bytes32 => Details) public details;
    mapping(IERC20 => uint256) public minimum;
    mapping(IERC20 => EnumerableSet.AddressSet) private _outputs;

    mapping(bytes32 id => Receipt) private _receipts;
    mapping(IERC20 input => mapping(address output => ReceiptConfig)) private _receiptConfigs;
    mapping(address receiptToken => Pair) private _receiptPairs;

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
    event ReceiptCreated(bytes32 indexed id, uint256 minted);
    event ReceiptPriced(bytes32 indexed id, uint256 proceeds);
    event ReceiptConfigUpdated(
        IERC20 indexed input,
        address indexed output,
        Token receiptToken,
        Oracle oracle,
        uint16 cutBps
    );
    event ReceiptClaimed(bytes32 indexed id);
    event ReceiptRedeemed(
        IERC20 indexed input,
        address indexed output,
        address indexed bearer,
        uint256 burned,
        uint256 paid
    );

    error ReceiptsDisabled(IERC20 input, address output);
    error ReceiptTokenLocked(IERC20 input, address output, Token receiptToken);
    error ReceiptTooSmall();
    error InvalidCutBps(uint16 cutBps);
    error ReceiptNotCancelable(bytes32 id);
    error InvalidReceiptAmount(bytes32 id, uint256 amount, uint256 minted);
    error ZeroPayout();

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

    function receiptNav(IERC20 input, address output) external view returns (uint256) {
        return _receiptNav(_receiptConfigs[input][output]);
    }

    /****************************************************************************************************************
     *                                            Redemption operations                                             *
     ****************************************************************************************************************/
    function onTransferReceived(
        address user,
        address /* from */,
        uint256 value,
        bytes calldata data
    ) external returns (bytes4) {
        Pair memory pair = _receiptPairs[msg.sender];
        if (pair.output != address(0)) {
            _claim(user, pair.input, pair.output, value, data);
            return IERC1363Receiver.onTransferReceived.selector;
        }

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
        require(withReceipt || order.deadline > block.timestamp, "Deadline passed");
        order.status = Status.EXECUTED;

        if (withReceipt) {
            uint256 proceeds = _quote(_receiptConfigs[input][output].oracle, input, output, inputValue);
            receipt.proceeds = proceeds.toUint128();
            emit ReceiptPriced(id, proceeds);
        }

        input.burn(address(this), inputValue);

        emit RedemptionExecuted(id, data);
    }

    function cancelRedemption(address user, Token input, address output, uint256 inputValue, bytes32 salt) external {
        bytes32 id = hashRedemptionId(user, input, output, inputValue, salt);

        Details storage order = details[id];
        require(order.status == Status.PENDING, "Operation is not pending");
        require(msg.sender == user || order.deadline <= block.timestamp, "Deadline not passed");
        require(_receipts[id].minted == 0, ReceiptNotCancelable(id));
        order.status = Status.CANCELED;

        IERC20(input).safeTransfer(user, inputValue);

        emit RedemptionCanceled(id);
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

    function setReceiptConfig(
        IERC20 input,
        address output,
        Token receiptToken,
        Oracle oracle,
        uint16 cutBps
    ) external restricted {
        ReceiptConfig storage config = _receiptConfigs[input][output];
        Token current = config.receiptToken;
        require(
            address(receiptToken) != address(0) && (address(current) == address(0) || current == receiptToken),
            ReceiptTokenLocked(input, output, current)
        );

        require(cutBps < 10_000, InvalidCutBps(cutBps));

        // Freeze the cuts accrued so far before the oracle or the rate changes.
        if (address(current) == address(0)) {
            Pair storage pair = _receiptPairs[address(receiptToken)];
            require(pair.output == address(0), ReceiptTokenLocked(pair.input, pair.output, receiptToken));
            (pair.input, pair.output) = (input, output);
            config.receiptNav = uint96(NAV_UNIT);
        } else {
            config.receiptNav = uint96(_receiptNav(config));
        }
        (uint80 round, , , , ) = oracle.latestRoundData();
        config.receiptToken = receiptToken;
        config.oracle = oracle;
        config.cutBps = cutBps;
        config.cutRound = uint64(round);

        emit ReceiptConfigUpdated(input, output, receiptToken, oracle, cutBps);
    }

    function withdraw(IERC20 token, address to, uint256 amount) external restricted {
        token.safeTransfer(to, amount);
    }

    /****************************************************************************************************************
     *                                                   Internal                                                   *
     ****************************************************************************************************************/
    function _mintReceipt(bytes32 id, address user, IERC20 input, address output, uint256 value) private {
        ReceiptConfig memory config = _receiptConfigs[input][output];
        require(address(config.receiptToken) != address(0), ReceiptsDisabled(input, output));

        uint256 minted = _quote(config.oracle, input, output, value).mulDiv(NAV_UNIT, _receiptNav(config));
        require(minted != 0, ReceiptTooSmall());

        _receipts[id].minted = minted.toUint128();
        emit ReceiptCreated(id, minted);
        config.receiptToken.mint(user, minted);
    }

    function _receiptNav(ReceiptConfig memory config) private view returns (uint256 nav) {
        nav = config.receiptNav;
        if (config.cutBps == 0) return nav;

        // One cut per NAV published since cutRound: nav * (1 - cutBps)^cuts, by squaring.
        (uint80 round, , , , ) = config.oracle.latestRoundData();
        uint256 factor = NAV_UNIT - uint256(config.cutBps) * 1e14;
        for (uint256 cuts = round - config.cutRound; cuts != 0; cuts >>= 1) {
            if (cuts & 1 == 1) nav = nav.mulDiv(factor, NAV_UNIT);
            factor = factor.mulDiv(factor, NAV_UNIT);
        }
    }

    function _claim(address user, IERC20 input, address output, uint256 value, bytes calldata data) private {
        uint256 paid;
        if (data.length == 0) {
            paid = value.mulDiv(_receiptNav(_receiptConfigs[input][output]), NAV_UNIT);
            emit ReceiptRedeemed(input, output, user, value, paid);
        } else {
            (uint256 inputValue, bytes32 salt) = abi.decode(data, (uint256, bytes32));
            bytes32 id = hashRedemptionId(user, input, output, inputValue, salt);
            Receipt memory receipt = _receipts[id];
            require(details[id].status == Status.EXECUTED, "Operation is not executed");
            require(value == receipt.minted, InvalidReceiptAmount(id, value, receipt.minted));
            details[id].status = Status.CLAIMED;
            paid = receipt.proceeds;
            emit ReceiptClaimed(id);
        }
        require(paid != 0, ZeroPayout());

        Token(msg.sender).burn(address(this), value);
        IERC20(output).safeTransfer(user, paid);
    }

    function _quote(Oracle oracle, IERC20 input, address output, uint256 value) private view returns (uint256) {
        return
            value.mulDiv(
                oracle.getLatestPrice().toUint256() * uint256(10) ** IERC20Metadata(output).decimals(),
                uint256(10) ** (IERC20Metadata(address(input)).decimals() + oracle.decimals())
            );
    }

    /****************************************************************************************************************
     *                                                 UUPS upgrade                                                 *
     ****************************************************************************************************************/
    function _authorizeUpgrade(address) internal view override {
        _checkRestricted(UUPSUpgradeable.upgradeToAndCall.selector);
    }
}
