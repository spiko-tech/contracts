// SPDX-License-Identifier: MIT

pragma solidity ^0.8.27;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { IERC1363Receiver } from "@openzeppelin/contracts/interfaces/IERC1363Receiver.sol";
import { Oracle } from "../oracle/Oracle.sol";
import { Token } from "./Token.sol";

/**
 * @dev Interface of {RedemptionV2}. Every function, event and getter of {Redemption} keeps its V1 signature, so the
 * backend and {InstantRedemption} can target V2 unchanged.
 *
 * On top of V1, a redemption can opt into a receipt. The redeemer then holds receiptTokens (a plain {Token}, one per
 * input/output pair, whose allowlist restricts holders to the borrower, the Morpho market and liquidators) and the
 * fund proceeds are paid on-chain to the redemption contract, then claimed:
 * - owner path ({claim}): the order owner burns the order's remaining receiptTokens and gets the remaining proceeds;
 * - bearer path ({claimAtReceiptNav}): any holder burns receiptTokens against a funded order at {receiptNav}.
 */
interface IRedemptionV2 is IERC1363Receiver {
    /****************************************************************************************************************
     *                                                  V1 surface                                                  *
     ****************************************************************************************************************/
    enum Status {
        NULL,
        PENDING,
        EXECUTED,
        CANCELED,
        CLAIMED // V2: receipt order paid out through {claim}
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

    /// @dev `data` is `abi.encode(output, salt)` as in V1, or `abi.encode(output, salt, true)` to request a receipt.
    // function onTransferReceived(address user, address from, uint256 value, bytes calldata data) -- inherited

    /// @dev Receipt orders also record their proceeds at the latest NAV of the pair oracle (NAV D), and stay executable
    /// after the deadline since their receiptTokens may not be available to {cancelRedemption}.
    function executeRedemption(
        address user,
        Token input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        bytes calldata data
    ) external;

    /// @dev Receipt orders also burn the receiptTokens minted to `user`.
    function cancelRedemption(address user, Token input, address output, uint256 inputValue, bytes32 salt) external;

    function registerOutput(IERC20 input, address output, bool enable) external;
    function setMinimum(IERC20 input, uint256 amount) external;

    /****************************************************************************************************************
     *                                                 V2 additions                                                 *
     ****************************************************************************************************************/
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

    event ReceiptMinted(bytes32 indexed id, address indexed user, uint256 amount);
    event ReceiptConfigUpdated(IERC20 indexed input, address indexed output, Token receiptToken, Oracle oracle);
    event ReceiptNavCut(IERC20 indexed input, address indexed output, uint256 receiptNav);
    event BatchFunded(IERC20 indexed input, address indexed output, uint48 indexed navDate, uint256 proceeds);
    event RedemptionClaimed(bytes32 indexed id, address indexed bearer, uint256 burned, uint256 paid);

    error ReceiptsDisabled(IERC20 input, address output);
    error ReceiptTokenLocked(IERC20 input, address output, Token receiptToken);
    error ReceiptTooSmall();
    error NotReceiptOrder(bytes32 id);
    error InvalidReceiptNav(uint256 receiptNav);
    error BatchAlreadyFunded(IERC20 input, address output, uint48 navDate);
    error BatchNotFunded(IERC20 input, address output, uint48 navDate);
    error EmptyBatch(IERC20 input, address output, uint48 navDate);
    error InsufficientFunds(address output, uint256 balance, uint256 required);
    error ReceiptAmountExceeded(bytes32 id, uint256 amount, uint256 available);
    error ZeroPayout(bytes32 id);

    function receipts(bytes32 id) external view returns (Receipt memory);
    function receiptConfig(IERC20 input, address output) external view returns (ReceiptConfig memory);
    function OWNER_CLAIM_PERIOD() external view returns (uint48);
    function batches(IERC20 input, address output, uint48 navDate) external view returns (uint208, uint48);
    /// @dev Output held for funded batches and not yet claimed.
    function reserved(address output) external view returns (uint256);
    /// @dev Price feed for the Morpho oracle adapter.
    function receiptNav(IERC20 input, address output) external view returns (uint256);

    /// @dev OPERATOR: the proceeds of `navDate` are in this contract. Opens {claim} and {claimAtReceiptNav}.
    function markFunded(IERC20 input, address output, uint48 navDate) external;

    /// @dev OPERATOR: lower the receipt price. `newNav` must be positive and not above the current one.
    function cutReceiptNav(IERC20 input, address output, uint256 newNav) external;

    /// @dev Owner path. Burns the order's remaining receiptTokens from the caller and pays it the remaining proceeds.
    function claim(Token input, address output, uint256 inputValue, bytes32 salt) external returns (uint256 paid);

    /// @dev Bearer path, open {OWNER_CLAIM_PERIOD} after funding. Burns `amount` receiptTokens from the caller and pays
    /// it `amount x receiptNav`, capped at the order's remaining proceeds. The order stays open for its owner.
    function claimAtReceiptNav(
        address user,
        Token input,
        address output,
        uint256 inputValue,
        bytes32 salt,
        uint256 amount
    ) external returns (uint256 paid);

    /// @dev ADMIN: the receiptToken of a pair is set once, the oracle can be replaced.
    function setReceiptConfig(IERC20 input, address output, Token receiptToken, Oracle oracle) external;

    /// @dev ADMIN: transfer out tokens held above {reserved}.
    function withdraw(IERC20 token, address to, uint256 amount) external;
}
