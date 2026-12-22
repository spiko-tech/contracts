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
import { Multicall } from "@openzeppelin/contracts/utils/Multicall.sol";
import { Oracle } from "../oracle/Oracle.sol";
import { PermissionManaged } from "../permissions/PermissionManaged.sol";
import { Redemption } from "./Redemption.sol";
import { Token } from "./Token.sol";

/**
 * @dev Redemption of fund tokens against a transferable receipt token.
 *
 * Fund tokens sent to this contract are submitted to the {Redemption} contract as a regular request owned by this
 * contract, and receipt tokens are minted to the sender. The stablecoin that settles the request is sent to this
 * contract, which pays it out against receipt tokens:
 * - owner path: once the operator has recorded the settlement with {settleReceipt}, the sender of the request sends
 *   back every receipt token minted for it and is paid the settled amount at once;
 * - bearer path: any holder sends receipt tokens with a salt, then calls {executeReceipt} after {MIN_DELAY} and one
 *   new oracle price, and is paid at the receipt price.
 *
 * Both paths are served from the same stablecoin balance, first come first served.
 */
/// @custom:security-contact security@spiko.tech
contract RedemptionReceipt is IERC1363Receiver, Initializable, PermissionManaged, UUPSUpgradeable, Multicall {
    using Math for uint256;
    using SafeCast for *;
    using SafeERC20 for IERC20;

    enum Status {
        NULL,
        CREATED,
        SETTLED,
        CLAIMED
    }

    struct Receipt {
        Status status;
        uint120 minted;
        uint120 proceeds;
    }

    struct Initiation {
        uint48 timepoint;
        uint80 round;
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

    uint48 public constant MIN_DELAY = 1 days;
    uint256 private constant NAV_UNIT = 1e18;

    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    Redemption public immutable redemption;

    mapping(bytes32 id => Receipt) private _receipts;
    mapping(bytes32 id => Initiation) private _initiations;
    mapping(IERC20 input => mapping(address output => ReceiptConfig)) private _receiptConfigs;
    mapping(address receiptToken => Pair) private _receiptPairs;

    event ReceiptCreated(
        bytes32 indexed id,
        address indexed user,
        IERC20 indexed input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        uint256 minted
    );
    event ReceiptSettled(bytes32 indexed id, uint256 proceeds);
    event ReceiptClaimed(bytes32 indexed id);
    event ReceiptInitiated(
        bytes32 indexed id,
        address indexed user,
        Token indexed receiptToken,
        uint256 value,
        bytes32 salt
    );
    event ReceiptExecuted(bytes32 indexed id, uint256 paid);
    event ReceiptConfigUpdated(
        IERC20 indexed input,
        address indexed output,
        Token receiptToken,
        Oracle oracle,
        uint16 cutBps
    );

    error ReceiptsDisabled(IERC20 input, address output);
    error ReceiptTokenLocked(IERC20 input, address output, Token receiptToken);
    error ReceiptTooSmall();
    error InvalidCutBps(uint16 cutBps);
    error InvalidData();
    error InvalidReceiptStatus(bytes32 id, Status status);
    error InvalidReceiptAmount(bytes32 id, uint256 amount, uint256 minted);
    error RedemptionNotExecuted(bytes32 id);
    error AlreadyInitiated(bytes32 id);
    error NotExecutable(bytes32 id);
    error ZeroPayout();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IAuthority _authority, Redemption _redemption) PermissionManaged(_authority) {
        redemption = _redemption;
        _disableInitializers();
    }

    /****************************************************************************************************************
     *                                                   Getters                                                    *
     ****************************************************************************************************************/
    function hashReceiptId(
        address user,
        IERC20 input,
        address output,
        uint256 inputValue,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(user, input, output, inputValue, salt));
    }

    function hashInitiationId(
        address user,
        Token receiptToken,
        uint256 value,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(user, receiptToken, value, salt));
    }

    function receipt(bytes32 id) external view returns (Receipt memory) {
        return _receipts[id];
    }

    function initiation(bytes32 id) external view returns (Initiation memory) {
        return _initiations[id];
    }

    function receiptConfig(IERC20 input, address output) external view returns (ReceiptConfig memory) {
        return _receiptConfigs[input][output];
    }

    function receiptNav(IERC20 input, address output) external view returns (uint256) {
        return _receiptNav(_receiptConfigs[input][output]);
    }

    /****************************************************************************************************************
     *                                              Receipt operations                                              *
     ****************************************************************************************************************/
    /**
     * @dev Single entry point, triggered by transferAndCall. The calling token and the data select the operation:
     * - fund token, data = (output, salt): request a redemption and mint receipt tokens;
     * - receipt token, data = (inputValue, salt) of a settled request: owner claim;
     * - receipt token, data = (salt): initiate a bearer redemption, completed by {executeReceipt}.
     */
    function onTransferReceived(
        address user,
        address /* from */,
        uint256 value,
        bytes calldata data
    ) external returns (bytes4) {
        Pair memory pair = _receiptPairs[msg.sender];
        if (pair.output == address(0)) {
            _create(user, IERC20(msg.sender), value, data);
        } else if (data.length == 64) {
            _claim(user, pair, value, data);
        } else if (data.length == 32) {
            _initiate(user, value, data);
        } else {
            revert InvalidData();
        }

        return IERC1363Receiver.onTransferReceived.selector;
    }

    /**
     * @dev Record the stablecoin amount owed to the owner of a receipt, once its request is executed in
     * {Redemption}. The amount is provided by the operator; the stablecoin itself is sent separately.
     */
    function settleReceipt(
        address user,
        IERC20 input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        uint256 proceeds
    ) external restricted {
        bytes32 id = hashReceiptId(user, input, output, inputValue, salt);

        Receipt storage rcpt = _receipts[id];
        require(rcpt.status == Status.CREATED, InvalidReceiptStatus(id, rcpt.status));
        require(proceeds != 0, ZeroPayout());

        (Redemption.Status status, ) = redemption.details(
            redemption.hashRedemptionId(address(this), input, output, inputValue, id)
        );
        require(status == Redemption.Status.EXECUTED, RedemptionNotExecuted(id));

        rcpt.status = Status.SETTLED;
        rcpt.proceeds = proceeds.toUint120();

        emit ReceiptSettled(id, proceeds);
    }

    /**
     * @dev Complete a bearer redemption initiated by the caller: burn the receipt tokens and pay them at the
     * current receipt price. Requires {MIN_DELAY} and one new oracle price since the initiation.
     */
    function executeReceipt(Token receiptToken, uint256 value, bytes32 salt) external {
        bytes32 id = hashInitiationId(msg.sender, receiptToken, value, salt);

        Initiation memory init = _initiations[id];
        Pair memory pair = _receiptPairs[address(receiptToken)];
        ReceiptConfig memory config = _receiptConfigs[pair.input][pair.output];
        require(init.timepoint != 0, NotExecutable(id));
        (uint80 round, , , , ) = config.oracle.latestRoundData();
        require(block.timestamp >= init.timepoint + MIN_DELAY && round > init.round, NotExecutable(id));
        delete _initiations[id];

        uint256 paid = value.mulDiv(_receiptNav(config), NAV_UNIT);
        require(paid != 0, ZeroPayout());

        emit ReceiptExecuted(id, paid);

        receiptToken.burn(address(this), value);
        IERC20(pair.output).safeTransfer(msg.sender, paid);
    }

    /****************************************************************************************************************
     *                                               Admin operations                                               *
     ****************************************************************************************************************/
    /**
     * @dev ADMIN: bind a receipt token to an input/output pair, and set its oracle and its cut per published price.
     * The receipt token of a pair cannot be changed. The output must be registered in {Redemption}.
     */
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

    /**
     * @dev ADMIN: manage the stablecoin balance, and recover fund tokens refunded by a canceled redemption request.
     */
    function withdraw(IERC20 token, address to, uint256 amount) external restricted {
        token.safeTransfer(to, amount);
    }

    /****************************************************************************************************************
     *                                                   Internal                                                   *
     ****************************************************************************************************************/
    function _create(address user, IERC20 input, uint256 value, bytes calldata data) private {
        (address output, bytes32 salt) = abi.decode(data, (address, bytes32));

        ReceiptConfig memory config = _receiptConfigs[input][output];
        require(address(config.receiptToken) != address(0), ReceiptsDisabled(input, output));

        bytes32 id = hashReceiptId(user, input, output, value, salt);
        require(_receipts[id].status == Status.NULL, InvalidReceiptStatus(id, _receipts[id].status));

        uint256 minted = _quote(config.oracle, input, output, value).mulDiv(NAV_UNIT, _receiptNav(config));
        require(minted != 0, ReceiptTooSmall());

        _receipts[id] = Receipt({ status: Status.CREATED, minted: minted.toUint120(), proceeds: 0 });
        emit ReceiptCreated(id, user, input, output, value, salt, minted);

        // Request owned by this contract. The receipt id is the salt, so that requests of different users differ.
        Token(address(input)).transferAndCall(address(redemption), value, abi.encode(output, id));
        config.receiptToken.mint(user, minted);
    }

    function _claim(address user, Pair memory pair, uint256 value, bytes calldata data) private {
        (uint256 inputValue, bytes32 salt) = abi.decode(data, (uint256, bytes32));
        bytes32 id = hashReceiptId(user, pair.input, pair.output, inputValue, salt);

        Receipt storage rcpt = _receipts[id];
        require(rcpt.status == Status.SETTLED, InvalidReceiptStatus(id, rcpt.status));
        require(value == rcpt.minted, InvalidReceiptAmount(id, value, rcpt.minted));
        rcpt.status = Status.CLAIMED;

        emit ReceiptClaimed(id);

        Token(msg.sender).burn(address(this), value);
        IERC20(pair.output).safeTransfer(user, rcpt.proceeds);
    }

    function _initiate(address user, uint256 value, bytes calldata data) private {
        bytes32 salt = abi.decode(data, (bytes32));
        bytes32 id = hashInitiationId(user, Token(msg.sender), value, salt);
        require(_initiations[id].timepoint == 0, AlreadyInitiated(id));

        Pair memory pair = _receiptPairs[msg.sender];
        (uint80 round, , , , ) = _receiptConfigs[pair.input][pair.output].oracle.latestRoundData();
        _initiations[id] = Initiation({ timepoint: block.timestamp.toUint48(), round: round });

        emit ReceiptInitiated(id, user, Token(msg.sender), value, salt);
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
