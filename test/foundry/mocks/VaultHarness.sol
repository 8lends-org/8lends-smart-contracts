// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import {Vault} from "../../../contracts/core/Vault.sol";

/// @dev Nothing in `Vault` writes `queuedLiabilities`, so the arithmetic that reads it is reached
///      only through this harness, which writes a promise the way the queue will.
contract VaultHarness is Vault {
    /// @dev A promise comes out of the backing the moment it is written, so that a ticket is not
    ///      counted twice — once as owed, once as balance.
    function writePromise(uint256 _owed) external {
        backing -= _owed;
        queuedLiabilities += _owed;
    }
}
