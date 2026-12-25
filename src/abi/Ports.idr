-- SPDX-License-Identifier: MPL-2.0
-- Ports.idr - port validity is decidable, and the decision is the predicate.
--
-- Types.idr has `isValidPort`, which decides the two bounds, and `ValidPort`,
-- the witness the ABI asks for; nothing connected them. `decValidPort` is a
-- sound and complete decision procedure for `ValidPort` itself, so a caller
-- holding a runtime port gets either the witness or a refutation.
--
-- No believe_me, postulate, assert_total, idris_crash or holes.

module Ports

import Data.Nat
import Decidable.Equality
import Types

%default total

||| The bounds decided by `isValidPort` are exactly `ValidPort`: build the
||| witness from them.
public export
validPortFromBounds : (p : Nat) -> LTE 1 p -> LTE p 65535 -> ValidPort p
validPortFromBounds p lo hi = MkValidPort p {gt = lo} {lt = hi}

||| ... and read them back.
public export
boundsFromValidPort : {0 p : Nat} -> ValidPort p -> (LTE 1 p, LTE p 65535)
boundsFromValidPort (MkValidPort p {gt = lo} {lt = hi}) = (lo, hi)

||| `ValidPort` is decidable: sound (a `Yes` carries the witness) and complete
||| (a `No` carries a refutation of every possible witness).
public export
decValidPort : (p : Nat) -> Dec (ValidPort p)
decValidPort p = case isValidPort p of
  Yes (lo, hi) => Yes (validPortFromBounds p lo hi)
  No contra    => No (\v => contra (boundsFromValidPort v))

||| Port 0 is rejected by the decision procedure's specification.
public export
portZeroRefuted : Not (ValidPort 0)
portZeroRefuted v = case fst (boundsFromValidPort v) of
  LTEZero impossible
  LTESucc _ impossible
