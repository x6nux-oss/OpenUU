import unittest

from release import commits_to_build, dev_builds, release_metadata, releases_to_delete


class ReleaseTests(unittest.TestCase):
    def test_every_commit_and_branch_deletion(self):
        self.assertEqual(commits_to_build({"after": "c3", "commits": [{"id": "c1"}, {"id": "c2"}, {"id": "c3"}]}), ["c1", "c2", "c3"])
        self.assertEqual(commits_to_build({"after": "c3", "commits": []}), ["c3"])
        self.assertEqual(commits_to_build({"after": "0", "deleted": True}), [])

    def test_tag_controls_version_and_channel(self):
        self.assertEqual(release_metadata("v0.9.0", "0.8.3")["version"], "0.9.0")
        self.assertEqual(release_metadata("v0.9.1-pre.12", "0.8.3")["build_version"], "0.9.1-pre.12")
        self.assertEqual(release_metadata("v0.9.1-pre.12", "0.8.3")["channel"], "beta")
        self.assertEqual(release_metadata("dev-20261207123456", "0.8.3")["build_version"], "0.8.3+dev-20261207123456")
        for tag in ("v0.8.4", "v0.9.0-pre.0", "v0.9.0-pre.01", "v0.9.0-exp.1", "dev-20261307123456", "dev-latest", "v1.0.0;echo bad"):
            with self.assertRaises(ValueError):
                release_metadata(tag, "0.8.3")

    def test_dev_tag_allocation_preserves_push_order(self):
        builds = dev_builds(["a", "b"], "2026-12-07T23:59:58Z", ["dev-20261207235959"])
        self.assertEqual(builds, [{"sha": "a", "tag": "dev-20261207235958"}, {"sha": "b", "tag": "dev-20261208000000"}])

    def test_cleanup_preserves_stable_and_other_channels(self):
        releases = [{"tag_name": f"dev-202612071234{index:02}", "prerelease": True} for index in range(9)]
        releases += [{"tag_name": f"v0.9.0-pre.{revision}", "prerelease": True} for revision in range(1, 12)]
        releases += [{"tag_name": "v0.8.3", "prerelease": False},
                     {"tag_name": "dev-20261207123459", "prerelease": True, "draft": True},
                     {"tag_name": "v0.9.0-pre.12", "prerelease": True, "draft": True},
                     {"tag_name": "v0.9.0-rc.1", "prerelease": True},
                     {"tag_name": "v0.9.0-exp.99", "prerelease": True}]
        self.assertEqual([item["tag_name"] for item in releases_to_delete(releases, "dev")],
                         [f"dev-202612071234{index:02}" for index in (3, 2, 1, 0)])
        self.assertEqual([item["tag_name"] for item in releases_to_delete(releases, "beta")],
                         ["v0.9.0-pre.1", "v0.9.0-exp.99"])
        self.assertEqual(releases_to_delete(releases, "stable"), [])


if __name__ == "__main__":
    unittest.main()
