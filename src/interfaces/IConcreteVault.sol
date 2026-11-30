// SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @title IConcreteVault - What the Concrete spoke needs from ctDefiUSDT
interface IConcreteVault is IERC4626 {
    /// @notice Whether Concrete paused the vault: its deposits and exits are closed, its share price still reads
    function paused() external view returns (bool);
}
