// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "./IStructAndEnum.sol";

interface IBotActionFacet {

    event emittedAction(BotActionType botActionType);

    function emitAction(BotConfigParams memory botConfigParams) external;

    function getActionInfo(BotConfigParams memory botConfigParams) external returns (ActionInfoData memory actionInfoData, InternalBotConfigParams memory internalParams);
}
