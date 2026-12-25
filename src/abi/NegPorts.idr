-- SPDX-License-Identifier: MPL-2.0
-- NegPorts.idr - NEGATIVE CONTROL. Deliberately FALSE; must be REFUSED by
-- Idris2. Not listed in abi.ipkg. Run `sh check-negative.sh`.

module NegPorts

import Data.Nat
import Types
import Ports

%default total

-- False: 0 is not a valid port (no proof of LTE 1 0 exists).
negPortZero : ValidPort 0
negPortZero = validPortFromBounds 0 (LTESucc LTEZero) LTEZero

-- False: the decision procedure cannot be claimed to accept port 0.
negDecZero : Ports.decValidPort 0 = Yes (MkValidPort 0)
negDecZero = Refl
