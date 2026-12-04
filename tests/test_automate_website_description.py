import json
import tempfile
import unittest
from pathlib import Path

import yaml

from scripts.automate_website_description import (
    get_tags_from_bashbrew,
    linux_packages_block,
    update_website_release,
)


def entry(tags: list) -> dict:
    # Shape of docker-library/bashbrew's github-actions/generate.sh matrix:
    # the entry name is its first tag; tags carry the image repo prefix.
    return {
        "name": tags[0],
        "meta": {"entries": [{"tags": [f"valkey-release-automation:{t}" for t in tags]}]},
    }


# Tags as valkey-container's generate-stackbrew-library.sh emits them.
BASHBREW = json.dumps({"matrix": {"include": [
    entry(["unstable", "unstable-trixie"]),
    entry(["9.2.0-rc2", "9.2-rc", "9.2.0-rc2-trixie", "9.2-rc-trixie"]),
    entry(["9.2.0-rc2-alpine", "9.2-rc-alpine", "9.2.0-rc2-alpine3.24", "9.2-rc-alpine3.24"]),
    entry(["9.1.3", "9.1", "9", "latest", "9.1.3-trixie", "9.1-trixie", "9-trixie", "trixie"]),
    entry(["9.1.3-alpine", "9.1-alpine", "9-alpine", "alpine",
           "9.1.3-alpine3.24", "9.1-alpine3.24", "9-alpine3.24", "alpine3.24"]),
]}})


class WebsiteTagsTest(unittest.TestCase):
    def test_rc_page_lists_only_its_own_tags(self) -> None:
        self.assertEqual(
            get_tags_from_bashbrew(BASHBREW, "9.2.0-rc2"),
            ["9.2.0-rc2", "9.2.0-rc2-trixie", "9.2.0-rc2-alpine", "9.2.0-rc2-alpine3.24"],
        )

    def test_ga_page_lists_only_its_own_tags(self) -> None:
        self.assertEqual(
            get_tags_from_bashbrew(BASHBREW, "9.1.3"),
            ["9.1.3", "9.1.3-trixie", "9.1.3-alpine", "9.1.3-alpine3.24"],
        )

    def test_missing_version_fails(self) -> None:
        with self.assertRaises(ValueError):
            get_tags_from_bashbrew(BASHBREW, "9.0.7")


# A cut-down .github/package-platforms.json with one platform of each kind.
PLATFORMS = {
    "rpm": {"arch": ["x86_64", "aarch64"], "platform": [
        {"name": "openSUSE Leap 15.6", "id": "opensuse-15.6", "family": "suse"},
        {"name": "Oracle Linux 9", "id": "el9", "family": "rhel"},
        {"name": "Rocky Linux 9", "id": "rocky9", "family": "rhel"},
        {"name": "Fedora 44", "id": "fedora44", "family": "rhel"},
    ]},
    "deb": {"arch": ["amd64", "arm64"], "platform": [
        {"name": "Debian 13 (Trixie)", "id": "debian13", "codename": "trixie"},
    ]},
    "apk": {"arch": ["x86_64"], "platform": [
        {"name": "Alpine 3.24", "id": "alpine3.24"},
    ]},
}

# The front matter of valkey-io.github.io's templates/valkey-website-template.md,
# with the linux_packages placeholder.
TEMPLATE = """---
title: "{version}"
date: {date}
extra:
    tag: "{version}"
    container_registry:
        -
            name: "Docker Hub"
            tags:
{tags}
{linux_packages}
    packages: []
---

Valkey {version} Release
"""


def front_matter(text: str) -> dict:
    return yaml.safe_load(text.split("---")[1])


class LinuxPackagesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.platforms = Path(self.dir.name) / "package-platforms.json"
        self.platforms.write_text(json.dumps(PLATFORMS))

    def render(self, version: str, template: str, platforms=None) -> str:
        template_file = Path(self.dir.name) / "template.md"
        template_file.write_text(template)
        update_website_release(version, str(template_file), BASHBREW, self.dir.name,
                               str(platforms) if platforms else None)
        return (Path(self.dir.name) / f"v{version.replace('.', '-')}.md").read_text()

    def test_block_lists_the_published_distributions(self) -> None:
        packages = yaml.safe_load(linux_packages_block("9.1.3", str(self.platforms)))
        self.assertEqual(packages["linux_packages"], {
            "repo": "https://download.valkey.io/packaging/valkey-9.1",
            "gpg_key": "https://download.valkey.io/packaging/GPG-KEY-valkey.asc",
            "distros": [
                {"id": "opensuse-15.6", "name": "openSUSE Leap 15.6", "type": "suse"},
                {"id": "el9", "name": "Oracle Linux 9 / RHEL 9", "type": "rpm"},
                {"id": "rocky9", "name": "Rocky Linux 9", "type": "rpm"},
                {"id": "fedora44", "name": "Fedora 44", "type": "rpm"},
                {"id": "debian13", "name": "Debian 13 (Trixie)", "type": "deb"},
            ],
        })

    def test_release_page_carries_the_packages(self) -> None:
        page = front_matter(self.render("9.1.3", TEMPLATE, self.platforms))
        self.assertEqual(page["extra"]["linux_packages"]["repo"],
                         "https://download.valkey.io/packaging/valkey-9.1")
        self.assertEqual(len(page["extra"]["linux_packages"]["distros"]), 5)
        self.assertEqual(page["extra"]["packages"], [])

    def test_no_packages_leaves_the_section_out(self) -> None:
        page = front_matter(self.render("9.1.3", TEMPLATE))
        self.assertNotIn("linux_packages", page["extra"])
        self.assertEqual(page["extra"]["tag"], "9.1.3")

    def test_template_without_the_placeholder_still_renders(self) -> None:
        template = TEMPLATE.replace("{linux_packages}\n", "")
        page = front_matter(self.render("9.1.3", template, self.platforms))
        self.assertNotIn("linux_packages", page["extra"])


if __name__ == "__main__":
    unittest.main()
