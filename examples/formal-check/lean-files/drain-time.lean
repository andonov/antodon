-- A model of the coding example's tank:drain_time/3 (examples/coding-agent), over the rationals.
def drainTime (litres outflow inflow : ℚ) : Option ℚ :=
  if inflow < outflow then some (litres / (outflow - inflow)) else none

-- It never drains when outflow ≤ inflow ...
theorem drain_never (l o i : ℚ) (h : o ≤ i) : drainTime l o i = none := by
  unfold drainTime; simp [not_lt.mpr h]

-- ... and when it does, the time is never negative.
theorem drain_nonneg (l o i t : ℚ) (hl : 0 ≤ l) (h : drainTime l o i = some t) : 0 ≤ t := by
  unfold drainTime at h
  split_ifs at h with hlt
  · simp at h; rw [← h]; exact div_nonneg hl (by linarith)

-- The card's own cases.
theorem drain_cases : drainTime 1000 100 0 = some 10 ∧ drainTime 1000 150 50 = some 10 ∧ drainTime 1000 50 50 = none := by
  unfold drainTime; norm_num
