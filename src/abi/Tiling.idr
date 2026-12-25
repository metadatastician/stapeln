-- SPDX-License-Identifier: MPL-2.0
-- Tiling.idr - struct layouts tile their byte range, proved against the
-- layout DEFINITIONS in Layout.idr (not against inlined copies of them).
--
-- Why this module exists. Layout.idr/Proofs.idr state size, last-field and
-- contiguity facts about literal field lists typed out a second time in each
-- theorem, so nothing ties them to `serviceSpecLayout` itself; and
-- `AllNonOverlapping` only relates ADJACENT fields although its doc says "all
-- pairs". Here one inductive witness, `Tiles`, is built for each real layout,
-- and size, bounds and ALL-PAIRS disjointness follow from general theorems.
--
-- No believe_me, postulate, assert_total, idris_crash or holes.

module Tiling

import Data.Nat
import Data.List
import Data.List.Elem
import Types
import Layout

%default total

-- ============================================================================
-- The tiling witness
-- ============================================================================

||| `Tiles start fs end`: the fields `fs`, in order, cover the byte range
||| [start, end) exactly, each beginning where the previous one ended.
public export
data Tiles : (start : Nat) -> (fs : List FieldLayout) -> (end : Nat) -> Type where
  TNil  : Tiles start [] start
  TCons : (f : FieldLayout)
       -> (atStart : offset f = start)
       -> (rest : Tiles (fieldEnd f) fs end)
       -> Tiles start (f :: fs) end

||| A relation holds between every earlier element and every later one.
public export
data Pairwise : (rel : a -> a -> Type) -> List a -> Type where
  PNil  : Pairwise rel []
  PCons : ((y : a) -> Elem y xs -> rel x y)
       -> Pairwise rel xs
       -> Pairwise rel (x :: xs)

-- ============================================================================
-- General theorems (any layout)
-- ============================================================================

||| `LTE` is reflexive (index given explicitly, so it works on erased ranges).
lteSelf : (n : Nat) -> LTE n n
lteSelf Z = LTEZero
lteSelf (S k) = LTESucc (lteSelf k)

||| `LTE` is transitive, with erased indices.
lteTrans : {0 a, b, c : Nat} -> LTE a b -> LTE b c -> LTE a c
lteTrans LTEZero _ = LTEZero
lteTrans (LTESucc p) (LTESucc q) = LTESucc (lteTrans p q)

||| A tiling has no gaps and no padding it does not name: the field sizes sum
||| to exactly the length of the range.
public export
tilesSum : {start : Nat} -> {0 end : Nat} -> {0 fs : List FieldLayout}
        -> Tiles start fs end -> start + sumFieldSizes fs = end
tilesSum {start} TNil = plusZeroRightNeutral start
tilesSum (TCons {fs = tl} f Refl rest) =
  rewrite plusAssociative (offset f) (size f) (sumFieldSizes tl) in
    tilesSum {start = fieldEnd f} rest

||| The end of a tiled range is determined by its start and its fields.
public export
tilesEndUnique : {start : Nat} -> {0 e1, e2 : Nat} -> {0 fs : List FieldLayout}
              -> Tiles start fs e1 -> Tiles start fs e2 -> e1 = e2
tilesEndUnique t1 t2 = trans (sym (tilesSum t1)) (tilesSum t2)

||| A tiled range does not run backwards.
public export
tilesMonotone : {start : Nat} -> {0 end : Nat} -> {0 fs : List FieldLayout}
             -> Tiles start fs end -> LTE start end
tilesMonotone {start} TNil = lteSelf start
tilesMonotone (TCons f Refl rest) =
  lteTrans (lteAddRight (offset f)) (tilesMonotone {start = fieldEnd f} rest)

||| Every field of a tiling starts at or after the start of the range.
public export
tilesLowerBound : {0 start, end : Nat} -> {0 fs : List FieldLayout}
               -> {0 g : FieldLayout}
               -> Tiles start fs end -> Elem g fs -> LTE start (offset g)
tilesLowerBound (TCons f Refl rest) Here = lteSelf (offset f)
tilesLowerBound (TCons f Refl rest) (There el) =
  lteTrans (lteAddRight (offset f)) (tilesLowerBound rest el)

||| Every field of a tiling ends at or before the end of the range: no field
||| reads or writes past the struct.
public export
tilesUpperBound : {0 start, end : Nat} -> {0 fs : List FieldLayout}
               -> {0 g : FieldLayout}
               -> Tiles start fs end -> Elem g fs -> LTE (fieldEnd g) end
tilesUpperBound (TCons f Refl rest) Here = tilesMonotone {start = fieldEnd f} rest
tilesUpperBound (TCons f Refl rest) (There el) = tilesUpperBound rest el

||| ALL pairs of fields of a tiling are non-overlapping, not only adjacent
||| ones: each field ends at or before every later field starts.
public export
tilesDisjoint : {0 start, end : Nat} -> {fs : List FieldLayout}
             -> Tiles start fs end -> Pairwise NonOverlapping fs
tilesDisjoint TNil = PNil
tilesDisjoint (TCons f Refl rest) =
  PCons (\g, el => ABeforeB f g {prf = tilesLowerBound rest el})
        (tilesDisjoint rest)

-- ============================================================================
-- The three ABI layouts, as defined in Layout.idr
-- ============================================================================
-- The names are written qualified: a bare lower-case `serviceSpecLayout` in a
-- type would be bound as a fresh implicit and the theorem would say nothing
-- about the real layout.

||| ServiceSpec tiles [0, 40).
public export
serviceSpecTiles : Tiles 0 (fields Layout.serviceSpecLayout)
                           (totalSize Layout.serviceSpecLayout)
serviceSpecTiles =
  TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl
  (TCons _ Refl TNil)))))

||| StackSpecHeader tiles [0, 32).
public export
stackSpecHeaderTiles : Tiles 0 (fields Layout.stackSpecHeaderLayout)
                               (totalSize Layout.stackSpecHeaderLayout)
stackSpecHeaderTiles =
  TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl TNil))))

||| ValidationFindingHeader tiles [0, 32).
public export
validationFindingHeaderTiles
  : Tiles 0 (fields Layout.validationFindingHeaderLayout)
            (totalSize Layout.validationFindingHeaderLayout)
validationFindingHeaderTiles =
  TCons _ Refl (TCons _ Refl (TCons _ Refl (TCons _ Refl TNil)))

-- Corollaries about the real definitions.

||| The declared total size of ServiceSpec is the sum of its field sizes.
public export
serviceSpecSizeSound : sumFieldSizes (fields Layout.serviceSpecLayout)
                     = totalSize Layout.serviceSpecLayout
serviceSpecSizeSound = tilesSum serviceSpecTiles

||| The declared total size of StackSpecHeader is the sum of its field sizes.
public export
stackSpecHeaderSizeSound : sumFieldSizes (fields Layout.stackSpecHeaderLayout)
                         = totalSize Layout.stackSpecHeaderLayout
stackSpecHeaderSizeSound = tilesSum stackSpecHeaderTiles

||| The declared total size of ValidationFindingHeader is the sum of its
||| field sizes.
public export
validationFindingHeaderSizeSound
  : sumFieldSizes (fields Layout.validationFindingHeaderLayout)
  = totalSize Layout.validationFindingHeaderLayout
validationFindingHeaderSizeSound = tilesSum validationFindingHeaderTiles

||| Every pair of ServiceSpec fields is non-overlapping.
public export
serviceSpecAllPairsDisjoint
  : Pairwise NonOverlapping (fields Layout.serviceSpecLayout)
serviceSpecAllPairsDisjoint = tilesDisjoint serviceSpecTiles

||| Every pair of StackSpecHeader fields is non-overlapping.
public export
stackSpecHeaderAllPairsDisjoint
  : Pairwise NonOverlapping (fields Layout.stackSpecHeaderLayout)
stackSpecHeaderAllPairsDisjoint = tilesDisjoint stackSpecHeaderTiles

||| Every pair of ValidationFindingHeader fields is non-overlapping.
public export
validationFindingHeaderAllPairsDisjoint
  : Pairwise NonOverlapping (fields Layout.validationFindingHeaderLayout)
validationFindingHeaderAllPairsDisjoint =
  tilesDisjoint validationFindingHeaderTiles

-- ============================================================================
-- Refutations (in-language negative controls)
-- ============================================================================

||| ServiceSpec does not tile [0, 41): the witness cannot be forged for a
||| wrong total size.
public export
serviceSpecNot41 : Not (Tiles 0 (fields Layout.serviceSpecLayout) 41)
serviceSpecNot41 t = case tilesEndUnique t serviceSpecTiles of
  Refl impossible

||| Two fields that overlap ([0,8) and [4,12)) tile no range at all.
public export
overlapNotTiled : {0 end : Nat}
               -> Not (Tiles 0 [MkFieldLayout "a" 0 8, MkFieldLayout "b" 4 8] end)
overlapNotTiled (TCons _ _ (TCons _ Refl _)) impossible

||| A layout with a gap ([0,8) then [16,24)) tiles no range at all.
public export
gapNotTiled : {0 end : Nat}
           -> Not (Tiles 0 [MkFieldLayout "a" 0 8, MkFieldLayout "b" 16 8] end)
gapNotTiled (TCons _ _ (TCons _ Refl _)) impossible
