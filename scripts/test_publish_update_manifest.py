"""Exercise the release manifest generator without calling GitHub."""
import importlib.util
import json
from pathlib import Path
from unittest import TestCase, mock

spec = importlib.util.spec_from_file_location("publish", Path(__file__).with_name("publish-update-manifest.py"))
publish = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publish)

REPO = "example/flyxmesh"
SHA = "a" * 64


def release(tag, names):
    return {
        "tag_name": tag,
        "assets": [
            {
                "name": name,
                "browser_download_url": f"https://github.com/{REPO}/releases/download/{tag}/{name}",
                "size": 123,
                "digest": f"sha256:{SHA}",
            }
            for name in names
        ],
    }


class ManifestTest(TestCase):
    def setUp(self):
        self.desktop = release("client-v1.1.0", [
            f"FlyxMesh-{platform}{suffix}.zip"
            for platform in ("darwin-arm64", "darwin-amd64", "windows-amd64")
            for suffix in ("", "-https-only")
        ])
        self.android = release("android-v1.2.0", [
            f"FlyxMesh-android-v1.2.0-{arch}.apk" for arch in ("arm64", "universal", "https-only")
        ])
        self.ios = release("ios-v1.3.0", ["FlyxMesh-ios-v1.3.0.ipa", "FlyxMesh-ios-v1.3.0-https-only.ipa"])
        self.releases = [self.desktop, self.android, self.ios]

    def test_pagination_and_stable_channels(self):
        pages = [[{"tag_name": "ios-v9.0.0", "draft": True}, {"tag_name": "client-v9.0.0-rc.1"},
                  {"tag_name": "android-v9.0.0", "prerelease": True}, self.desktop], [self.ios, self.android]]
        with mock.patch.object(publish, "run_gh", return_value=json.dumps(pages)):
            releases = publish.fetch_releases(REPO)
        manifest, source = publish.build_manifest(REPO, releases)
        for rel in self.releases:
            publish.validate_manifest(manifest, releases, rel["tag_name"])
        self.assertEqual(manifest["desktop"]["assets"]["windows-amd64"]["sha256"], SHA)
        self.assertEqual([v["version"] for v in source["apps"][0]["versions"]], ["1.3.0"])
        for missing in ("ios-v9.0.0", "client-v9.0.0-rc.1", "android-v9.0.0", "ios-v1.4.0"):
            with self.assertRaises(ValueError):
                publish.validate_manifest(manifest, releases, missing)

    def test_unfinished_release_cannot_overwrite_shared_manifest(self):
        asset = self.android["assets"].pop()
        manifest, _ = publish.build_manifest(REPO, self.releases)
        with self.assertRaisesRegex(ValueError, "Incomplete"):
            publish.validate_manifest(manifest, self.releases, self.ios["tag_name"])
        self.android["assets"].append(asset)
        del asset["digest"]
        manifest, _ = publish.build_manifest(REPO, self.releases)
        with self.assertRaisesRegex(ValueError, "Invalid asset"):
            publish.validate_manifest(manifest, self.releases, self.android["tag_name"])

    def test_validate_checksums_against_release_asset_digest(self):
        self.ios["assets"].append({"name": "SHA256SUMS.txt", "id": 11})
        name = self.ios["assets"][0]["name"]
        with mock.patch.object(publish, "fetch_asset_text", return_value=f"{'b' * 64}  {name}\n"):
            with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                publish.build_manifest(REPO, self.releases)

    def test_build_numbers_are_retained_only_for_unchanged_tags(self):
        old = {
            "android": {"tag": self.android["tag_name"], "version_code": 42},
            "ios": {"tag": "ios-v1.2.0", "build_number": 11},
        }
        self.releases.append({"tag_name": publish.MANIFEST_TAG, "assets": [{"name": "updates.json", "id": 5}]})
        manifest, _ = publish.build_manifest(REPO, self.releases)
        with mock.patch.object(publish, "fetch_asset_text", return_value=json.dumps(old)):
            publish.keep_build_numbers(REPO, manifest, self.releases)
        self.assertEqual(manifest["android"]["version_code"], 42)
        self.assertNotIn("build_number", manifest["ios"])
