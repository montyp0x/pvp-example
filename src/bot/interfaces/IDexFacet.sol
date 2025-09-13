// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "../libraries/util/Util.sol";

import {IDexActionsFacet} from "./dex/IDexActionsFacet.sol";
import {IDexViewFacet}   from "./dex/IDexViewFacet.sol";
import {IDexManageFacet} from "./dex/IDexManageFacet.sol";
import {IDexArbitrageFacet} from "./dex/IDexArbitrageFacet.sol";
import {IDexQuotesFacet} from "./dex/IDexQuotesFacet.sol";


interface IDexFacet is IDexActionsFacet, IDexViewFacet, IDexManageFacet, IDexArbitrageFacet, IDexQuotesFacet {
}