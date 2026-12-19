import unittest
import os, sys

sys.path.insert(0, os.path.dirname(__file__))
import agent

def make_frame(bg=(240, 240, 240)):
    row = bytes([0]) + bytes(bg) * 1920
    return bytearray(row * 1080)

def paint_rect(buf, x0, y0, w, h, rgb):
    r, g, b = rgb
    for y in range(max(0, y0), min(1080, y0 + h)):
        base = y * agent.ROW_STRIDE + 1
        for x in range(max(0, x0), min(1920, x0 + w)):
            o = base + x * 3
            buf[o] = r; buf[o+1] = g; buf[o+2] = b

class TestAgentFrameFreshness(unittest.TestCase):
    def setUp(self):
        self.base = make_frame((240, 240, 240))
        self.focus = (1001, 0, 0, 1920, 1080)

    def test_unrelated_local_animation_not_stale(self):
        cur = bytearray(self.base)
        # Animated spinner far from click target (100, 100) -> at (1600, 80)
        paint_rect(cur, 1600, 80, 60, 60, (20, 120, 220))
        act = {"frame": "sha_a", "kind": "click", "x": 300, "y": 400}
        self.assertTrue(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, self.focus,
            unobscured_checker=lambda x, y: True,
        ))

    def test_target_region_changed_is_stale(self):
        cur = bytearray(self.base)
        # Button at click target (300, 400) changes significantly
        paint_rect(cur, 270, 380, 60, 40, (220, 30, 30))
        act = {"frame": "sha_a", "kind": "click", "x": 300, "y": 400}
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, self.focus,
            unobscured_checker=lambda x, y: True,
        ))

    def test_window_switch_or_resize_is_stale(self):
        cur = bytearray(self.base)
        paint_rect(cur, 1600, 80, 20, 20, (20, 120, 220))
        act = {"frame": "sha_a", "kind": "click", "x": 300, "y": 400}
        # Different foreground window ID
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, (2002, 0, 0, 1920, 1080),
            unobscured_checker=lambda x, y: True,
        ))
        # Same window ID but moved/resized
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, (1001, 50, 50, 1280, 720),
            unobscured_checker=lambda x, y: True,
        ))

    def test_popup_occlusion_is_stale(self):
        cur = bytearray(self.base)
        paint_rect(cur, 1600, 80, 10, 10, (10, 10, 10))
        act = {"frame": "sha_a", "kind": "click", "x": 300, "y": 400}
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, self.focus,
            unobscured_checker=lambda x, y: False,
        ))

    def test_global_navigation_is_stale(self):
        cur = bytearray(self.base)
        # >20% of screen changed (e.g. full page navigation)
        paint_rect(cur, 500, 0, 1000, 600, (30, 40, 50))
        act = {"frame": "sha_a", "kind": "click", "x": 100, "y": 100}
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_b", self.base, cur, self.focus, self.focus,
            unobscured_checker=lambda x, y: True,
        ))

    def test_mismatched_frame_hash_always_stale(self):
        act = {"frame": "sha_old", "kind": "click", "x": 300, "y": 400}
        self.assertFalse(agent.is_frame_fresh(
            act, "sha_a", "sha_a", self.base, self.base, self.focus, self.focus,
        ))

if __name__ == "__main__":
    unittest.main()
