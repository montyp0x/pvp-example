// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "../../interfaces/IBlockGetter.sol";
import "../../interfaces/Modifiers.sol";
import "../../interfaces/IBotActionFacet.sol";
import "../../libraries/core/LibCoreStorage.sol";

contract BotActionFacet is IBotActionFacet, Modifiers {

    bytes32 constant BOT_ACTION_STORAGE_POSITION = keccak256("bot.action.storage");

    struct BotActionStorage {
        address blockGetter;
        uint256 index;
    }

    function botActionStorage() internal pure returns (BotActionStorage storage ds) {
        bytes32 position = BOT_ACTION_STORAGE_POSITION;
        assembly {
            ds.slot := position
        }
    }

    function setBotActionParams(BotActionStorage memory args) external onlyAdmin {
        botActionStorage().blockGetter = args.blockGetter;
        botActionStorage().index = args.index; 
    }


    function emitAction(BotConfigParams memory botConfigParams) public onlyAdmin { 

        require(botConfigParams.index > botActionStorage().index, "The command is outdated");

        ActionInfoData memory actionInfoData;

        if (botConfigParams.botInstruction == BotInstruction.TRANSFER) {
            actionInfoData.botActionType = BotActionType.TRANSFER;
        }


        BotActionType forceAction = actionInfoData.botActionType;

        if (forceAction == BotActionType.NOTHING) {
            
        } 

        botActionStorage().index = botConfigParams.index;

        emit emittedAction(actionInfoData.botActionType);
    }





    function getActionInfo(BotConfigParams memory botConfigParams) public returns (ActionInfoData memory actionInfoData, InternalBotConfigParams memory internalParams) { // override

        internalParams.botInstruction = botConfigParams.botInstruction;

        internalParams.usdcBalance = 0;
    }
}