#!/usr/bin/env python3
"""Regression tests for scripts/render-cask.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

SCRIPT_PATH = Path(__file__).resolve().with_name("render-cask.py")


def load_render_cask_module():
    """Dynamically load scripts/render-cask.py as a Python module for testing."""
    spec = importlib.util.spec_from_file_location("render_cask", SCRIPT_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load module spec from {SCRIPT_PATH}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


render_cask_mod = load_render_cask_module()


class RenderCaskTests(unittest.TestCase):
    """Verify rendered Homebrew Cask metadata, upgrade quit lifecycle, and syntax."""

    SAMPLE_SHA256 = "9c2c0c7534305701033ae28e4f1baa22e58a2e1118d947e2505c7097bcbc8e04"

    def test_unsigned_cask_uses_symbol_macos_dependency_and_quits_app_on_upgrade(self) -> None:
        """Verify unsigned Cask output includes modern macOS stanza, postflight_steps, and uninstall quit."""
        spec = render_cask_mod.CaskSpec(
            version="0.3.6",
            sha256=self.SAMPLE_SHA256,
            signed=False,
        )
        rendered = render_cask_mod.render_cask(spec)

        self.assertIn("  depends_on macos: :sonoma\n", rendered)
        self.assertNotIn('depends_on macos: ">= :sonoma"', rendered)
        self.assertIn('  uninstall quit: "com.swnb.LynxBar"\n', rendered)
        self.assertIn("  postflight_steps do\n", rendered)
        self.assertIn('    run "/usr/bin/xattr",\n', rendered)
        self.assertIn('        args: ["-cr", "{{appdir}}/LynxBar.app"]\n', rendered)
        self.assertNotIn("  postflight do", rendered)
        self.assertNotIn("system_command", rendered)

        postflight_idx = rendered.index("  postflight_steps do")
        uninstall_idx = rendered.index('  uninstall quit: "com.swnb.LynxBar"')
        zap_idx = rendered.index("  zap trash: [")
        self.assertLess(postflight_idx, uninstall_idx)
        self.assertLess(uninstall_idx, zap_idx)

        render_cask_mod.verify_rendered_ruby_in_temp(rendered)

    def test_signed_cask_omits_postflight_and_keeps_uninstall_quit(self) -> None:
        """Verify signed Cask output omits unsigned postflight_steps while keeping uninstall quit."""
        spec = render_cask_mod.CaskSpec(
            version="0.3.6",
            sha256=self.SAMPLE_SHA256,
            signed=True,
        )
        rendered = render_cask_mod.render_cask(spec)

        self.assertIn("  depends_on macos: :sonoma\n", rendered)
        self.assertIn('  uninstall quit: "com.swnb.LynxBar"\n', rendered)
        self.assertNotIn("postflight", rendered)
        self.assertIn(
            'url "https://github.com/swnb/lynxbar/releases/download/v#{version}/LynxBar-#{version}-universal.dmg"',
            rendered,
        )

        app_idx = rendered.index('  app "LynxBar.app"')
        uninstall_idx = rendered.index('  uninstall quit: "com.swnb.LynxBar"')
        zap_idx = rendered.index("  zap trash: [")
        self.assertLess(app_idx, uninstall_idx)
        self.assertLess(uninstall_idx, zap_idx)

        render_cask_mod.verify_rendered_ruby_in_temp(rendered)


if __name__ == "__main__":
    unittest.main()
