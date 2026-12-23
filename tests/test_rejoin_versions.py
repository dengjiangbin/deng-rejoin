"""Tests for GitHub tag + manifest version list and install command builders."""

from __future__ import annotations

import json
import os
import unittest
import unittest.mock
from pathlib import Path

from agent import rejoin_versions as rv


def _write_manifest(path: Path, data: list) -> None:
    path.write_text(json.dumps(data), encoding="utf-8")


class RejoinVersionMergeTests(unittest.TestCase):
    def test_stable_before_beta_in_sort(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_sort_manifest.json"
        _write_manifest(
            manifest,
            [
                {"version": "v2.0.0", "channel": "beta", "visible": True, "install_ref": "refs/tags/v2.0.0"},
                {"version": "v1.0.0", "channel": "stable", "visible": True, "install_ref": "refs/tags/v1.0.0"},
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                out = rv.merge_version_sources(tag_names=[], include_dev_for_admin=True)
            self.assertEqual(out[0].channel, "stable")
            self.assertEqual(out[-1].channel, "beta")
        finally:
            manifest.unlink(missing_ok=True)

    def test_recommended_stable_before_non_recommended_stable(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_rec_manifest.json"
        _write_manifest(
            manifest,
            [
                {
                    "version": "v1.0.0",
                    "channel": "stable",
                    "recommended": True,
                    "label": "v1.0.0 Stable",
                    "install_ref": "refs/tags/v1.0.0",
                    "visible": True,
                },
                {
                    "version": "v1.0.1",
                    "channel": "stable",
                    "recommended": False,
                    "label": "v1.0.1 Stable",
                    "install_ref": "refs/tags/v1.0.1",
                    "visible": True,
                },
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                out = rv.merge_version_sources(tag_names=[], include_dev_for_admin=False)
            self.assertEqual(out[0].version, "v1.0.0")
            self.assertTrue(out[0].recommended)
        finally:
            manifest.unlink(missing_ok=True)

    def test_beta_hidden_for_public_by_default(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_beta_manifest.json"
        _write_manifest(
            manifest,
            [
                {"version": "v1.0.0", "channel": "stable", "visible": True, "install_ref": "refs/tags/v1.0.0"},
                {"version": "v2.0.0", "channel": "beta", "visible": True, "install_ref": "refs/tags/v2.0.0"},
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                out = rv.merge_version_sources(tag_names=[], include_dev_for_admin=False)
            self.assertEqual([v.version for v in out], ["v1.0.0"])
        finally:
            manifest.unlink(missing_ok=True)

    def test_beta_shown_when_public_beta_env(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_beta2_manifest.json"
        _write_manifest(
            manifest,
            [
                {"version": "v1.0.0", "channel": "stable", "visible": True, "install_ref": "refs/tags/v1.0.0"},
                {"version": "v2.0.0", "channel": "beta", "visible": True, "install_ref": "refs/tags/v2.0.0"},
            ],
        )
        try:
            with unittest.mock.patch.dict(
                "os.environ",
                {"REJOIN_VERSIONS_MANIFEST": str(manifest), "REJOIN_PUBLIC_BETA": "1"},
            ):
                out = rv.merge_version_sources(tag_names=[], include_dev_for_admin=False)
            self.assertGreaterEqual(len(out), 2)
            self.assertTrue(any(v.channel == "beta" for v in out))
        finally:
            manifest.unlink(missing_ok=True)

    def test_refs_heads_main_in_internal_merge_only(self) -> None:
        """Branch manifest rows are internal_only; public merge omits them."""
        manifest = Path(__file__).resolve().parent / "_tmp_main_manifest.json"
        _write_manifest(
            manifest,
            [
                {
                    "version": "main-dev",
                    "channel": "dev",
                    "install_ref": "refs/heads/main",
                    "visible": False,
                    "visibility": "admin",
                }
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                pub = rv.merge_version_sources(tag_names=[], include_internal_channels=False)
                internal = rv.merge_version_sources(tag_names=[], include_internal_channels=True)
            self.assertEqual(pub, [])
            self.assertEqual(len(internal), 1)
            self.assertEqual(internal[0].version, "main-dev")
            self.assertEqual(internal[0].install_ref, "refs/heads/main")
            self.assertTrue(internal[0].internal_only)
        finally:
            manifest.unlink(missing_ok=True)

    def test_public_sees_stable_when_tags_and_internal_manifest_coexist(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_coexist_manifest.json"
        _write_manifest(
            manifest,
            [
                {
                    "version": "main-dev",
                    "channel": "dev",
                    "install_ref": "refs/heads/main",
                    "visible": False,
                    "visibility": "admin",
                },
                {
                    "version": "v1.0.0",
                    "channel": "stable",
                    "visible": True,
                    "install_ref": "refs/tags/v1.0.0",
                },
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                pub = rv.merge_version_sources(tag_names=["v1.0.0"], include_internal_channels=False)
                internal = rv.merge_version_sources(tag_names=["v1.0.0"], include_internal_channels=True)
            pub_versions = {v.version for v in pub}
            self.assertEqual(pub_versions, {"v1.0.0"})
            self.assertTrue(any(v.version == "main-dev" for v in internal))
            self.assertTrue(any(v.version == "v1.0.0" for v in internal))
        finally:
            manifest.unlink(missing_ok=True)

    def test_empty_tags_and_empty_manifest(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_empty_manifest.json"
        _write_manifest(manifest, [])
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}):
                out = rv.merge_version_sources(tag_names=[], include_dev_for_admin=False)
            self.assertEqual(out, [])
        finally:
            manifest.unlink(missing_ok=True)

    def test_manifest_source_used_when_github_returns_empty(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_git_empty_manifest.json"
        _write_manifest(
            manifest,
            [
                {
                    "version": "v1.0.0",
                    "channel": "stable",
                    "visible": True,
                    "install_ref": "refs/tags/v1.0.0",
                    "recommended": True,
                }
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}), unittest.mock.patch.object(
                rv, "fetch_github_tag_names", return_value=[]
            ):
                out = rv.list_public_rejoin_versions(include_internal_channels=False)
            self.assertEqual(len(out), 1)
            self.assertEqual(out[0].version, "v1.0.0")
        finally:
            manifest.unlink(missing_ok=True)

    def test_list_public_empty_when_only_internal_manifest_rows(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_internal_only_manifest.json"
        _write_manifest(
            manifest,
            [
                {
                    "version": "main-dev",
                    "channel": "dev",
                    "install_ref": "refs/heads/main",
                    "visible": False,
                    "visibility": "admin",
                }
            ],
        )
        try:
            with unittest.mock.patch.dict("os.environ", {"REJOIN_VERSIONS_MANIFEST": str(manifest)}), unittest.mock.patch.object(
                rv, "fetch_github_tag_names", return_value=[]
            ):
                pub = rv.list_public_rejoin_versions(include_internal_channels=False)
                internal = rv.list_public_rejoin_versions(include_internal_channels=True)
            self.assertEqual(pub, [])
            self.assertEqual(len(internal), 1)
            self.assertEqual(internal[0].version, "main-dev")
        finally:
            manifest.unlink(missing_ok=True)


class InstallCommandTests(unittest.TestCase):
    def test_v100_uses_refs_tags_in_url_and_env(self) -> None:
        info = rv.RejoinVersionInfo(
            version="v1.0.0",
            channel="stable",
            label="v1.0.0 Stable",
            install_ref="refs/tags/v1.0.0",
        )
        cmd = rv.build_full_install_command("dengjiangbin", "deng-tool-rejoin", info.install_ref)
        self.assertIn("refs/tags/v1.0.0", cmd)
        self.assertIn("raw.githubusercontent.com/dengjiangbin/deng-tool-rejoin/refs/tags/v1.0.0/install.sh", cmd)
        self.assertNotIn("/main/", cmd)
        self.assertIn("DENG_REJOIN_INSTALL_REF=refs/tags/v1.0.0", cmd)

    def test_format_instructions_has_desktop_and_mobile(self) -> None:
        info = rv.RejoinVersionInfo(
            version="v1.0.0",
            channel="stable",
            label="v1.0.0 Stable",
            install_ref="refs/tags/v1.0.0",
        )
        text = rv.format_install_instructions_plain(info)
        self.assertIn("Install DENG Tool: Rejoin v1.0.0", text)
        self.assertIn("Desktop Copy:", text)
        self.assertIn("Mobile Copy:", text)
        self.assertNotIn("After install:", text)
        self.assertIn("dengrejoin.com/install/", text)
        self.assertNotIn("raw.githubusercontent.com", text)

    def test_selected_public_version_uses_pinned_install_endpoint(self) -> None:
        """Select Version copy must install the selected immutable version, not /latest."""
        info = rv.RejoinVersionInfo(
            version="v1.0.0",
            channel="stable",
            label="Version 1.0.0",
            install_ref="refs/tags/v1.0.0",
        )
        text = rv.format_install_instructions_plain(info)
        self.assertIn("dengrejoin.com/install/v1.0.0", text)
        self.assertNotIn("/install/latest", text)
        self.assertNotIn("/install/test/latest", text)

    def test_format_instructions_contains_only_desktop_and_mobile_copy(self) -> None:
        """Output must NOT contain version metadata, channel, visibility, or deng-rejoin."""
        info = rv.RejoinVersionInfo(
            version="v1.0.0",
            channel="stable",
            label="v1.0.0 Stable",
            install_ref="refs/tags/v1.0.0",
        )
        text = rv.format_install_instructions_plain(info)
        for forbidden in (
            "Selected version",
            "Channel:",
            "Visibility:",
            "Internal testing",
            "After install",
        ):
            self.assertNotIn(forbidden, text, msg=f"Unexpected text in output: {forbidden!r}")
        self.assertEqual(text.count("Desktop Copy:"), 1, "Desktop Copy must appear exactly once")
        self.assertEqual(text.count("Mobile Copy:"), 1, "Mobile Copy must appear exactly once")

    def test_mobile_copy_is_single_backtick_inline_code(self) -> None:
        info = rv.RejoinVersionInfo(
            version="v1.0.0",
            channel="stable",
            label="v1.0.0",
            install_ref="refs/tags/v1.0.0",
        )
        cmd = "curl -fsSL https://dengrejoin.com/install/v1.0.0 -o install.sh && bash install.sh"
        text = rv.format_install_instructions_plain(info)
        mobile = text.split("Mobile Copy:\n", 1)[1]
        self.assertEqual(mobile, f"`{cmd}`")
        self.assertNotIn("```", mobile)
        self.assertEqual(mobile.count("`"), 2)
        self.assertNotIn("\n", mobile)
        self.assertFalse(mobile.startswith(" "))

    def test_public_manifest_option_text_is_clean(self) -> None:
        manifest = Path(__file__).resolve().parent / "_tmp_versions_clean.json"
        manifest.write_text(
            json.dumps(
                [
                    {
                        "version": "v1.0.0",
                        "channel": "stable",
                        "visibility": "public",
                        "install_ref": "refs/tags/v1.0.0",
                        "notes": "Frozen public stable release. Immutable artifact.",
                        "enabled": True,
                    },
                    {
                        "version": "main-dev",
                        "channel": "dev",
                        "visibility": "admin",
                        "install_ref": "refs/heads/main",
                        "description": "Owner/admin testing only",
                        "enabled": True,
                    },
                ]
            ),
            encoding="utf-8",
        )
        try:
            with unittest.mock.patch.dict(os.environ, {"REJOIN_VERSIONS_MANIFEST": str(manifest)}, clear=False):
                versions = rv.merge_version_sources(tag_names=[])
            self.assertEqual(len(versions), 1)
            self.assertEqual(versions[0].label, "v1.0.0")
            self.assertEqual(versions[0].description, "Install v1.0.0")
            blob = json.dumps([versions[0].label, versions[0].description])
            self.assertNotIn("frozen public stable release", blob.lower())
            self.assertNotIn("\U0001f4dc", versions[0].label)
            self.assertNotIn("\U0001f4e6", versions[0].label)
            self.assertNotIn("refs/tags", blob)
            self.assertNotIn("sha", blob.lower())
        finally:
            manifest.unlink(missing_ok=True)

    def test_main_dev_install_command_uses_refs_heads_in_raw_url(self) -> None:
        info = rv.RejoinVersionInfo(
            version="main-dev",
            channel="dev",
            label="main-dev",
            install_ref="refs/heads/main",
            internal_only=True,
        )
        cmd = rv.build_full_install_command("dengjiangbin", "deng-tool-rejoin", info.install_ref)
        self.assertIn("DENG_REJOIN_INSTALL_REF=refs/heads/main", cmd)
        self.assertIn(
            "raw.githubusercontent.com/dengjiangbin/deng-tool-rejoin/refs/heads/main/install.sh",
            cmd,
        )

    def test_format_internal_instructions_no_metadata_only_copy_blocks(self) -> None:
        """Internal versions also output only Desktop/Mobile Copy — no metadata text."""
        info = rv.RejoinVersionInfo(
            version="main-dev",
            channel="dev",
            label="main-dev",
            install_ref="refs/heads/main",
            internal_only=True,
            description="Owner/admin testing only",
        )
        with unittest.mock.patch.dict(os.environ, {}, clear=False):
            text = rv.format_install_instructions_plain(info)
        self.assertNotIn("Visibility: owner/admin/tester only", text)
        self.assertNotIn("Internal testing only", text)
        self.assertNotIn("Selected version", text)
        self.assertNotIn("After install", text)
        self.assertIn("Desktop Copy:", text)
        self.assertIn("Mobile Copy:", text)
        self.assertIn("install/test/latest", text)
        self.assertNotIn("raw.githubusercontent.com", text)


class InstallShRefTests(unittest.TestCase):
    def test_install_sh_documents_env_ref(self) -> None:
        raw = (Path(__file__).resolve().parents[1] / "install.sh").read_text(encoding="utf-8")
        self.assertIn("DENG_REJOIN_INSTALL_REF", raw)
        self.assertIn("INSTALL_REF", raw)


class PanelAndDocsConsistencyTests(unittest.TestCase):
    def test_panel_embed_title(self) -> None:
        from agent.license_panel import BUTTON_SELECT_VERSION, build_panel_buttons, build_panel_embed

        self.assertEqual(build_panel_embed()["title"], "DENG Tool: Rejoin Panel")
        buttons = build_panel_buttons()[0]["components"]
        generate = buttons[0]
        self.assertEqual(generate.get("style"), 5)
        self.assertEqual(generate.get("url"), "https://tool.deng.my.id")
        self.assertNotIn("custom_id", generate)
        ids = [b["custom_id"] for b in buttons[1:]]
        self.assertIn(BUTTON_SELECT_VERSION, ids)

    def test_public_install_doc_avoids_update_command(self) -> None:
        root = Path(__file__).resolve().parents[1]
        text = (root / "docs" / "PUBLIC_INSTALL.md").read_text(encoding="utf-8").lower()
        self.assertNotIn("deng-rejoin-update", text)

    def test_public_beginner_docs_use_select_version_not_long_guides(self) -> None:
        root = Path(__file__).resolve().parents[1]
        nu = (root / "docs" / "NEW_USER_TERMUX_GUIDE.md").read_text(encoding="utf-8")
        self.assertIn("Rejoin Panel", nu)
        self.assertIn("Select Version", nu)
        self.assertNotIn("deng-rejoin-update", nu.lower())
        lowered = nu.lower()
        for fragment in (
            "## useful commands",
            "## troubleshooting",
            "## start table",
            "## package auto",
            "## username",
            "## private server",
        ):
            self.assertNotIn(fragment, lowered, msg=fragment)


if __name__ == "__main__":
    unittest.main()
