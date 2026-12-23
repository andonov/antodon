-- Unit conversions, exactly (rational numbers, no rounding).
-- 36 m³/h in L/s: 36 · 1000 L / 3600 s
theorem flow_36_m3h_is_10_ls : (36 : ℚ) * 1000 / 3600 = 10 := by norm_num
-- A 6000 Wh battery at 250 W lasts 24 h
theorem battery_hours : (6000 : ℚ) / 250 = 24 := by norm_num
-- Any flow q in m³/h is q / 3.6 L/s
theorem m3h_to_ls (q : ℚ) : q * 1000 / 3600 = q / (36 / 10) := by ring
