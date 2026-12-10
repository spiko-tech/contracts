// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { IERC1363Receiver } from "@openzeppelin/contracts/interfaces/IERC1363Receiver.sol";
import { Oracle } from "../oracle/Oracle.sol";
import { Token } from "./Token.sol";

/**
 * @dev DRAFT interface for RedemptionV2. Every V1 function, event and storage getter is kept with the same signature,
 * so the backend, subgraph-free indexers and {InstantRedemption} can point at V2 unchanged.
 *
 * New: a redemption can opt into a "receipt". The redeemer then gets receiptTokens (a plain {Token} instance, one per
 * input/output pair, whitelisted to Spiko Finance, Morpho markets and liquidators) and the fund proceeds are paid
 * on-chain to this contract, then claimed.
 */
interface IRedemptionV2 is IERC1363Receiver {
    /************************************************* V1 (unchanged) *************************************************/
    enum Status {
        NULL,
        PENDING,
        EXECUTED,
        CANCELED,
        // new
        FUNDED,
        CLAIMED
    }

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

    function MAX_DELAY() external view returns (uint48);
    function details(bytes32 id) external view returns (Status status, uint48 deadline);
    function minimum(IERC20 input) external view returns (uint256);
    function outputsFor(IERC20 input) external view returns (address[] memory);
    function hashRedemptionId(
        address user,
        IERC20 input,
        address output,
        uint256 inputValue,
        bytes32 salt
    ) external pure returns (bytes32);

    /// @dev `data` = abi.encode(output, salt) as in V1, or abi.encode(output, salt, true) to request a receipt.
    // function onTransferReceived(address user, address from, uint256 value, bytes calldata data) -- inherited

    /// @dev Receipt orders: also reads NAV D from the pair oracle and records `proceeds` and `navDate`.
    function executeRedemption(
        address user,
        Token input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        bytes calldata data
    ) external;

    /// @dev Receipt orders: also burns the receiptTokens minted for the order, from `user`.
    function cancelRedemption(address user, Token input, address output, uint256 inputValue, bytes32 salt) external;

    function registerOutput(IERC20 input, address output, bool enable) external;
    function setMinimum(IERC20 input, uint256 amount) external;

    /************************************************* V2 additions **************************************************/
    struct Receipt {
        uint256 minted; // receiptTokens minted at initiation: inputValue x latest NAV / receiptNav
        uint256 redeemedByBearers; // receiptTokens burned through {claimAtReceiptNav}
        uint256 paidToBearers; // output paid through {claimAtReceiptNav}
        uint256 proceeds; // inputValue x NAV D, set at execution
        uint48 navDate; // oracle timepoint of NAV D, set at execution
    }

    struct ReceiptConfig {
        Token receiptToken; // address(0) = receipts disabled for the pair
        Oracle oracle; // fund NAV in output currency
        uint256 receiptNav; // output units per receiptToken, 18 decimals
    }

    event ReceiptMinted(bytes32 indexed id, address indexed user, uint256 amount);
    event NavDateFunded(IERC20 indexed input, address indexed output, uint48 indexed navDate, uint256 amount);
    event ReceiptClaimed(bytes32 indexed id, address indexed user, uint256 burned, uint256 paid);
    event ReceiptClaimedByBearer(bytes32 indexed id, address indexed bearer, uint256 burned, uint256 paid);
    event ReceiptConfigUpdated(IERC20 indexed input, address indexed output, Token receiptToken, Oracle oracle);
    event ReceiptNavCut(IERC20 indexed input, address indexed output, uint256 oldNav, uint256 newNav);

    function receipts(bytes32 id) external view returns (Receipt memory);
    function receiptConfig(IERC20 input, address output) external view returns (ReceiptConfig memory);
    /// @dev Price feed for the Morpho oracle adapter.
    function receiptNav(IERC20 input, address output) external view returns (uint256);
    function isFunded(IERC20 input, address output, uint48 navDate) external view returns (bool);

    /// @dev OPERATOR: proceeds for `navDate` have landed in this contract. Moves its EXECUTED receipt orders to FUNDED.
    function markFunded(IERC20 input, address output, uint48 navDate) external;

    /// @dev OPERATOR: daily decay of the receipt price. `newNav` <= current.
    function cutReceiptNav(IERC20 input, address output, uint256 newNav) external;

    /// @dev Owner path. Burns `minted - redeemedByBearers` from `user` (msg.sender), pays `proceeds - paidToBearers`.
    function claim(Token input, address output, uint256 inputValue, bytes32 salt) external returns (uint256 paid);

    /// @dev Bearer path (liquidators). Burns `amount` from msg.sender, pays `amount x receiptNav`. Order stays FUNDED.
    function claimAtReceiptNav(bytes32 id, uint256 amount) external returns (uint256 paid);

    /// @dev ADMIN: enable receipts for a pair. Requires `output` registered for `input`.
    function setReceiptConfig(IERC20 input, address output, Token receiptToken, Oracle oracle) external;
}
