import json
import sys
import logging
from datetime import datetime

logging.basicConfig(level=logging.DEBUG, format="%(asctime)s - %(levelname)s - %(message)s")

def get_tags_from_bashbrew(json_str: str, version: str) -> list:
    try:
        data = json.loads(json_str)
            
        # A release page lists the tags pinned to its own version, never the
        # line's moving aliases ("9.2", "9.2-rc"), which later releases take
        # over. valkey-container tags an rc as "9.2.0-rc2", "9.2.0-rc2-trixie",
        # ..., so an rc and a GA match the same way.
        target_tags = []
        for entry in data["matrix"]["include"]:
            if version in entry["name"]:
                meta_entries = entry.get("meta", {}).get("entries", [])
                if meta_entries:
                    for tag in meta_entries[0].get("tags", []):
                        clean_tag = tag.split(":")[-1]
                        if version in clean_tag:
                            target_tags.append(clean_tag)

        if not target_tags:
            raise ValueError(f"no container tags for {version} in the bashbrew output")
        return target_tags
    except Exception as e:
        logging.error(f"Error getting tags from bashbrew: {e}")
        raise

PACKAGING_URL = "https://download.valkey.io/packaging"


def distro_name(platform: dict) -> str:
    # Oracle Linux packages are the ones RHEL users install, so say so.
    name = platform["name"]
    if platform["id"].startswith("el") and name.startswith("Oracle Linux "):
        name += " / RHEL " + name.rsplit(" ", 1)[-1]
    return name


def linux_packages_block(version: str, platforms_file: str) -> str:
    """The linux_packages entry of a release page's extra front matter.

    There is one repository per release line, holding every release of the
    line. The distributions come from package-platforms.json, the matrix
    packages.yml built and published this release for. APK is left out until
    its repositories are published.
    """
    with open(platforms_file) as f:
        platforms = json.load(f)
    line = ".".join(version.split(".")[:2])

    distros = []
    for platform in platforms["rpm"]["platform"]:
        kind = "suse" if platform["family"] == "suse" else "rpm"
        distros.append((platform["id"], distro_name(platform), kind))
    for platform in platforms["deb"]["platform"]:
        distros.append((platform["id"], distro_name(platform), "deb"))

    lines = [
        "    linux_packages:",
        f'        repo: "{PACKAGING_URL}/valkey-{line}"',
        f'        gpg_key: "{PACKAGING_URL}/GPG-KEY-valkey.asc"',
        "        distros:",
    ]
    lines += [
        f'            - {{ id: "{id_}", name: "{name}", type: "{kind}" }}'
        for id_, name, kind in distros
    ]
    return "\n".join(lines)


def update_website_release(version: str, template_file: str, bashbrew_json: str, output_path: str,
                           platforms_file: str | None = None) -> None:
    try:
        with open(template_file, 'r') as f:
            template = f.read()

        tags = get_tags_from_bashbrew(bashbrew_json, version)
        tags_section = "\n".join(f"                - \"{tag}\"" for tag in tags)

        file_path = f"{output_path}/v{version.replace('.', '-')}.md"

        # Without published packages the placeholder renders as an empty
        # line. A template without the placeholder ignores the argument.
        linux_packages = linux_packages_block(version, platforms_file) if platforms_file else ""

        content = template.format(
            version=version,
            date=datetime.now().strftime("%Y-%m-%d"),
            tags=tags_section,
            linux_packages=linux_packages,
        )

        with open(file_path, 'w') as f:
            f.write(content)

    except Exception as e:
        logging.error(f"Error updating website release: {e}")
        raise

if __name__ == "__main__":
    if len(sys.argv) not in (5, 6):
        logging.error("Usage: python automate_website_description.py <version> <template_file> <bashbrew_json_string> <output_path> [<package_platforms_json>]")
        sys.exit(1)

    try:
        update_website_release(*sys.argv[1:])
    except Exception as e:
        logging.error(f"An unexpected error occurred: {e}")
        sys.exit(1)