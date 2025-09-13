// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

struct BotConfigParams {  
    BotInstruction botInstruction;
    uint256 amount;
    uint256 futurePrice;

    uint256[] slippageLimitToBuy;  // ранее maxToken0SlippageAllowable
    uint256[] slippageLimitToSell; // ранее maxToken1SlippageAllowable

    uint256 index;
}

struct InternalBotConfigParams {
    uint256 usdcCollateral;
    uint256 ethBorrow;
    uint256 ethCollateral;
    uint256 usdcBorrow;
    uint256 freeUsdc;
    uint256[] ethAvailableToBuy;  // Сколько WETH может быть куплено, чтобы не превысить заданный слиппедж
    uint256[] ethAvailableToSell; // Сколько WETH может быть продано, чтобы не превысить заданный слиппедж ethAvailableToSell

    uint256 usdcCollateralFactor;
    uint256 ethCollateralFactor;
    uint256 creditRemaining;

    uint256 index;
    uint256 usdcBalance;
    
    BotInstruction botInstruction;
}

// Это передает нам менеджер
enum BotInstruction {
    NOTHING,
    LONG,
    SHORT,
    TRANSFER
}

// Это вычисляется из того, что передал менеджер (BotInstruction) и текущей ситуации в блокчейне 
enum BotActionType {
    NOTHING,
    TRANSFER
}

struct ActionInfoData {
    BotActionType botActionType;
}