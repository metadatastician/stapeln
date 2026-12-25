-- SPDX-License-Identifier: MPL-2.0
-- NegTiling.idr - NEGATIVE CONTROL. This module is deliberately FALSE and
-- must be REFUSED by Idris2. It is not listed in abi.ipkg. Run
-- `sh check-negative.sh` in this directory: it passes only if every claim
-- below is rejected with a type error (not a parse or import error).

module NegTiling

import Data.Nat
import Data.List
import Types
import Layout
import Tiling

%default total

-- False: ServiceSpec is 40 bytes, not 41.
negWrongTotal : Tiles 0 (fields Layout.serviceSpecLayout) 41
negWrongTotal =
  TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl
  (TCons _ Refl TNil)))))

-- False: the field sizes of StackSpecHeader do not sum to 40.
negWrongSum : sumFieldSizes (fields Layout.stackSpecHeaderLayout) = 40
negWrongSum = Refl

-- False: ServiceSpec does not start at byte 8.
negWrongStart : Tiles 8 (fields Layout.serviceSpecLayout) 40
negWrongStart =
  TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl
  (TCons _ Refl TNil)))))
