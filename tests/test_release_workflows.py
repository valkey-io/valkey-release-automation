import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

WORKFLOWS = Path(".github/workflows")


def workflow(name: str) -> str:
    return (WORKFLOWS / name).read_text(encoding="utf-8")


class ReleaseWorkflowCoverageTest(unittest.TestCase):
    def run_build_release_inputs(
        self, **overrides: str
    ) -> tuple[subprocess.CompletedProcess[str], dict[str, str]]:
        build = yaml.safe_load(workflow("build-release.yml"))
        script = build["jobs"]["process-inputs"]["steps"][0]["run"]
        env = os.environ.copy()
        payload = {
            "version": "9.2.0",
            "environment": "dev",
            "source_sha": "",
        }
        if "PAYLOAD_RELEASE_COMPONENTS" in overrides:
            payload["release_components"] = overrides["PAYLOAD_RELEASE_COMPONENTS"]
        env.update(
            {
                "GH_TOKEN": "",
                "REPO_OWNER": "valkey-io",
                "EVENT_NAME": "repository_dispatch",
                "PAYLOAD_VERSION": "9.2.0",
                "PAYLOAD_ENVIRONMENT": "dev",
                "PAYLOAD_SOURCE_SHA": "",
                "PAYLOAD_RELEASE_COMPONENTS": "",
                "PAYLOAD_JSON": json.dumps(payload),
                "INPUT_VERSION": "",
                "INPUT_ENVIRONMENT": "",
                "INPUT_SOURCE_SHA": "",
                "INPUT_RELEASE_COMPONENTS": "",
                "WORKFLOW_REF": "refs/heads/main",
            }
        )
        env.update(overrides)

        with tempfile.TemporaryDirectory() as temp_dir:
            output_path = Path(temp_dir) / "github-output"
            env["GITHUB_OUTPUT"] = str(output_path)
            result = subprocess.run(
                ["bash", "-c", script],
                cwd=Path.cwd(),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            outputs = {}
            if output_path.exists():
                outputs = dict(
                    line.split("=", 1)
                    for line in output_path.read_text(encoding="utf-8").splitlines()
                )
        return result, outputs

    def test_qualification_builds_every_non_publishing_family(self) -> None:
        text = workflow("qualify-release.yml")
        for contract in (
            "workflow_call:",
            "default: reusable",
            "source_sha: ${{ inputs.source_sha }}",
            "qualify-linux-x86-archives:",
            "qualify-linux-arm-archives:",
            "qualify-packages:",
            "publish: false",
            "qualification-summary:",
            "Enforce the complete release matrix",
            '"$X86_COUNT" -ne 2',
            '"$RPM_JOBS" -ne 28',
            '"$APK_JOBS" -ne 6',
        ):
            self.assertIn(contract, text)

    def test_production_keeps_all_release_outputs(self) -> None:
        text = workflow("build-release.yml")
        for job in (
            "update-valkey-hashes:",
            "update-valkey-container:",
            "update-valkey-doc:",
            "update-valkey-helm:",
            "release-build-linux-x86-packages:",
            "release-build-linux-arm-packages:",
            "release-build-packages:",
            "update-try-valkey:",
            "update-valkey-website:",
            "trigger-valkey-bundle:",
        ):
            self.assertIn(job, text)
        self.assertIn("environment: release-publish", text)
        self.assertIn('SOURCE_SHA="$TAG_SHA"', text)
        self.assertIn('WORKFLOW_REF" != "refs/heads/main"', text)
        self.assertIn('"$APPROVER" != "$TRIGGERING_ACTOR"', text)
        self.assertIn('CURRENT_SHA=$(gh api "repos/${REPO}/commits/main"', text)
        self.assertIn('"$GITHUB_SHA" == "$CURRENT_SHA"', text)
        self.assertIn("Production automation is stale:", text)
        self.assertIn("release-publish must disable admin bypass", text)
        self.assertIn('if has("can_admins_bypass") then .can_admins_bypass else true end', text)
        self.assertNotIn(".can_admins_bypass // true", text)

    def test_release_page_lists_packages_after_they_are_published(self) -> None:
        build = yaml.safe_load(workflow("build-release.yml"))
        website_job = build["jobs"]["update-valkey-website"]
        # Ordering only: the page update must not depend on the packages
        # succeeding in this run.
        self.assertIn("release-build-packages", website_job["needs"])
        self.assertNotIn("needs.release-build-packages.result", website_job["if"])

        website = yaml.safe_load(workflow("update-valkey-website.yml"))
        steps = website["jobs"]["update-website"]["steps"]
        ids = [step.get("id") for step in steps]
        self.assertLess(ids.index("linux-packages"), ids.index("update-website"))
        update = steps[ids.index("update-website")]
        self.assertEqual(update["env"]["PLATFORMS"], "${{ steps.linux-packages.outputs.platforms }}")
        self.assertIn('${PLATFORMS:+"$PLATFORMS"}', update["run"])

    def test_archive_and_package_builds_use_exact_source_sha(self) -> None:
        archives = workflow("call-build-linux-archives.yml")
        packages = workflow("packages.yml")
        self.assertIn("ref: ${{ inputs.source_sha != '' && inputs.source_sha || inputs.version }}", archives)
        self.assertIn("HEAD_SHA=$(git rev-parse HEAD)", archives)
        self.assertIn("source_sha:", packages)
        self.assertIn("valkey/archive/${SHA}.tar.gz", packages)
        self.assertIn("SOURCE_SHA: ${{ inputs.source_sha }}", packages)
        self.assertIn('SOURCE_SHA="$TAG_SHA"', packages)
        self.assertIn("source_sha: ${{ steps.derive.outputs.source_sha }}", packages)
        # One per package build family: RPM, DEB and APK.
        self.assertEqual(
            packages.count("SOURCE_SHA: ${{ needs.process-inputs.outputs.source_sha }}"),
            3,
        )
        self.assertEqual(
            packages.count("          SHA: ${{ needs.process-inputs.outputs.source_sha }}"),
            3,
        )

    def test_zstd_version_gate_uses_initialized_variables(self) -> None:
        archives = workflow("call-build-linux-archives.yml")
        self.assertIn("IFS=. read -r MAJOR MINOR _", archives)
        self.assertIn(
            "if (( MAJOR > 9 || (MAJOR == 9 && MINOR >= 2) ));",
            archives,
        )

    def test_release_component_list_gates_each_job(self) -> None:
        text = workflow("build-release.yml")
        components = {
            "run_archives": (
                "generate-build-matrix",
                "release-build-linux-x86-packages",
                "release-build-linux-arm-packages",
            ),
            "run_hashes": ("update-valkey-hashes",),
            "run_packages": ("release-build-packages",),
            "run_container": ("update-valkey-container",),
            "run_docs": ("update-valkey-doc",),
            "run_helm": ("update-valkey-helm",),
            "run_try_valkey": ("update-try-valkey",),
            "run_website": ("update-valkey-website",),
            "run_bundle": ("trigger-valkey-bundle",),
        }
        jobs = yaml.safe_load(text)["jobs"]
        inputs = yaml.load(text, Loader=yaml.BaseLoader)["on"]["workflow_dispatch"][
            "inputs"
        ]
        release_components = inputs["release_components"]
        self.assertEqual(release_components["type"], "string")
        self.assertEqual(
            release_components["default"],
            "archives,hashes,packages,container,docs,helm,"
            "try-valkey,website,bundle",
        )
        self.assertIn(
            "github.event.client_payload.release_components",
            text,
        )

        for component, gated_jobs in components.items():
            self.assertIn(
                f"echo \"{component}=${{{component.upper()}}}\"",
                text,
            )
            for job in gated_jobs:
                self.assertIn(component, str(jobs[job].get("if", "")), job)

        approval_condition = str(jobs["prod-approval"].get("if", ""))
        self.assertNotIn("run_", approval_condition)

    def test_release_components_preserve_legacy_and_tarball_only_calls(self) -> None:
        component_outputs = (
            "run_archives",
            "run_hashes",
            "run_packages",
            "run_container",
            "run_docs",
            "run_helm",
            "run_try_valkey",
            "run_website",
            "run_bundle",
        )

        legacy_result, legacy_outputs = self.run_build_release_inputs()
        self.assertEqual(
            legacy_result.returncode,
            0,
            legacy_result.stdout + legacy_result.stderr,
        )
        for component in component_outputs:
            self.assertEqual(legacy_outputs[component], "true", component)

        tarball_result, tarball_outputs = self.run_build_release_inputs(
            PAYLOAD_RELEASE_COMPONENTS="archives"
        )
        self.assertEqual(
            tarball_result.returncode,
            0,
            tarball_result.stdout + tarball_result.stderr,
        )
        self.assertEqual(tarball_outputs["run_archives"], "true")
        for component in component_outputs[1:]:
            self.assertEqual(tarball_outputs[component], "false", component)

    def test_release_components_expand_their_dependency_trees(self) -> None:
        dependencies = {
            "archives": {"run_archives"},
            "hashes": {"run_hashes"},
            "packages": {"run_packages"},
            "container": {"run_container", "run_hashes"},
            "docs": {"run_docs", "run_hashes"},
            "helm": {"run_helm", "run_container", "run_hashes"},
            "try-valkey": {"run_try_valkey", "run_hashes"},
            "website": {
                "run_website",
                "run_container",
                "run_hashes",
            },
            "bundle": {"run_bundle", "run_container", "run_hashes"},
        }
        component_outputs = {
            "run_archives",
            "run_hashes",
            "run_packages",
            "run_container",
            "run_docs",
            "run_helm",
            "run_try_valkey",
            "run_website",
            "run_bundle",
        }

        for selected, expected in dependencies.items():
            with self.subTest(selected=selected):
                result, outputs = self.run_build_release_inputs(
                    PAYLOAD_RELEASE_COMPONENTS=selected
                )
                self.assertEqual(
                    result.returncode,
                    0,
                    result.stdout + result.stderr,
                )
                enabled = {
                    component
                    for component in component_outputs
                    if outputs[component] == "true"
                }
                self.assertEqual(enabled, expected)

    def test_explicit_empty_dispatch_does_not_select_every_component(self) -> None:
        result, outputs = self.run_build_release_inputs(
            PAYLOAD_RELEASE_COMPONENTS=""
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(outputs, {})
        self.assertIn(
            "release_components must contain at least one component.",
            result.stdout + result.stderr,
        )

    def test_release_component_list_supports_multiple_outputs(self) -> None:
        result, outputs = self.run_build_release_inputs(
            PAYLOAD_RELEASE_COMPONENTS="archives, packages"
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stdout + result.stderr,
        )
        enabled = {
            component
            for component, value in outputs.items()
            if component.startswith("run_") and value == "true"
        }
        self.assertEqual(enabled, {"run_archives", "run_packages"})

    def test_candidate_code_never_shares_a_job_with_oidc(self) -> None:
        archives = workflow("call-build-linux-archives.yml")
        try_valkey = workflow("update-try-valkey.yml")
        archives = "\n".join(line for line in archives.splitlines() if not line.lstrip().startswith("#"))
        try_valkey = "\n".join(line for line in try_valkey.splitlines() if not line.lstrip().startswith("#"))
        archive_build = archives.split("  publish-valkey:", 1)[0]
        archive_publish = archives.split("  publish-valkey:", 1)[1]
        try_build = try_valkey.split("  upload-try-valkey:", 1)[0]
        try_publish = try_valkey.split("  upload-try-valkey:", 1)[1]
        self.assertNotIn("id-token: write", archive_build)
        self.assertNotIn("Configure AWS credentials", archive_build)
        self.assertIn("persist-credentials: false", archive_build)
        self.assertIn("id-token: write", archive_publish)
        self.assertNotIn("Make Valkey", archive_publish)
        self.assertNotIn("id-token: write", try_build)
        self.assertNotIn("Configure AWS credentials", try_build)
        self.assertEqual(
            try_build.count("persist-credentials: false"),
            try_build.count("uses: actions/checkout@"),
        )
        self.assertIn("id-token: write", try_publish)
        self.assertNotIn("Build Try Valkey image", try_publish)

    def test_apk_build_and_test_never_hold_credentials(self) -> None:
        # Packages are signed with a throwaway key in build-apk; only the
        # publish job may ever see the repository signing key or AWS.
        jobs = yaml.safe_load(workflow("packages.yml"))["jobs"]
        for name in ("build-apk", "test-apk"):
            job = jobs[name]
            text = yaml.safe_dump(job)
            self.assertEqual(job["permissions"], {"contents": "read"}, name)
            self.assertNotIn("secrets.", text, name)
            self.assertNotIn("id-token", text, name)
            checkouts = [s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@")]
            self.assertTrue(checkouts, name)
            for step in checkouts:
                self.assertIs(step["with"]["persist-credentials"], False, name)
        # A failed APK build or test must block publication like RPM/DEB.
        self.assertIn("build-apk", jobs["publish-to-s3"]["needs"])
        self.assertIn("test-apk", jobs["publish-to-s3"]["needs"])

    def test_apk_signing_key_is_confined_to_the_publish_job(self) -> None:
        # The APK repository key is as sensitive as GPG_PRIVATE_KEY: only
        # publish-to-s3 may read it, and only as a file for the signing
        # container, which then runs without network.
        for path in sorted(WORKFLOWS.glob("*.yml")):
            jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
            for name, job in jobs.items():
                if path.name == "packages.yml" and name == "publish-to-s3":
                    continue
                self.assertNotIn("APK_PRIVATE_KEY", yaml.safe_dump(job), f"{path.name}:{name}")
        publish = yaml.safe_load(workflow("packages.yml"))["jobs"]["publish-to-s3"]
        steps = {step.get("name"): step for step in publish["steps"]}
        write = steps["Write APK signing key"]
        self.assertEqual(write["env"], {"APK_PRIVATE_KEY": "${{ secrets.APK_PRIVATE_KEY }}"})
        self.assertIn("umask 077", write["run"])
        self.assertIn('"${APK_KEY_FILE:-}"', steps["Sign packages and upload to S3"]["run"])
        self.assertEqual(steps["Remove APK signing key"]["if"], "always()")
        names = [step.get("name") for step in publish["steps"]]
        self.assertLess(names.index("Write APK signing key"), names.index("Sign packages and upload to S3"))
        self.assertEqual(names[-1], "Remove APK signing key")
        self.assertIn("github.ref == 'refs/heads/main'", publish["if"])
        publish_script = Path("scripts/publish-to-s3.sh").read_text(encoding="utf-8")
        self.assertIn("docker run --rm --network none", publish_script)
        self.assertIn("--cap-drop ALL", publish_script)
        self.assertIn("does not match", publish_script)
        # Only the keyed step mounts the private key, and it never mounts the
        # repository directory that is uploaded to S3.
        self.assertEqual(publish_script.count("/apk-key/private.rsa:ro"), 1)
        keyed = publish_script.split("apk_keyed() {", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("/apk-key/private.rsa:ro", keyed)
        self.assertNotIn(":/repo", keyed)
        keyless = publish_script.split("apk_keyless() {", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("APK_KEY_FILE", keyless)

    def test_hash_and_website_commits_are_signed_off(self) -> None:
        hashes = workflow("update-valkey-hashes.yml")
        website = workflow("update-valkey-website.yml")
        self.assertIn("source_sha:", hashes)
        self.assertIn('SHA=$(jq -r', hashes)
        self.assertIn("git commit -s", hashes)
        self.assertEqual(website.count("git commit -s"), 2)

    def test_release_candidates_update_the_website(self) -> None:
        jobs = yaml.safe_load(workflow("build-release.yml"))["jobs"]
        self.assertNotIn("-rc", jobs["update-valkey-website"]["if"])

    def test_cross_repo_qualification_checks_out_automation_implementation(self) -> None:
        qualification = workflow("qualify-release.yml")
        packages = workflow("packages.yml")
        self.assertNotIn("inputs.automation_repo", qualification)
        self.assertNotIn("inputs.automation_ref", qualification)
        self.assertNotIn("automation_repo:", packages)
        self.assertNotIn("automation_ref:", packages)
        checkout_count = packages.count("uses: actions/checkout@")
        self.assertGreater(checkout_count, 0)
        self.assertEqual(
            packages.count("repository: ${{ job.workflow_repository }}"),
            checkout_count,
        )
        self.assertEqual(
            packages.count("ref: ${{ job.workflow_sha }}"),
            checkout_count,
        )
        self.assertNotIn("github.workflow_sha", qualification)
        self.assertNotIn("github.workflow_sha", packages)
        self.assertIn("AUTOMATION_SHA: ${{ job.workflow_sha }}", qualification)
        self.assertIn("AUTOMATION_REPO: ${{ job.workflow_repository }}", qualification)
        self.assertIn("automation_sha:", qualification)
        self.assertIn("value: ${{ jobs.validate-inputs.outputs.automation_sha }}", qualification)
        self.assertIn("ref: ${{ needs.validate-inputs.outputs.automation_sha }}", qualification)

    def test_production_helpers_use_the_approved_automation_revision(self) -> None:
        for name in (
            "update-valkey-container.yml",
            "update-try-valkey.yml",
            "update-valkey-website.yml",
            "update-valkey-helm.yml",
        ):
            text = workflow(name)
            self.assertIn("repository: ${{ job.workflow_repository }}", text, name)
            self.assertIn("ref: ${{ job.workflow_sha }}", text, name)
            self.assertNotIn(
                "repository: ${{ github.repository_owner }}/valkey-release-automation",
                text,
                name,
            )

    def test_release_path_uses_one_automation_approval(self) -> None:
        build = workflow("build-release.yml")
        packages = workflow("packages.yml")
        self.assertEqual(build.count("environment: release-publish"), 1)
        self.assertIn("release_gate_passed: true", build)
        self.assertIn("release_gate_passed:", packages)
        # The standalone deployment gates were removed by maintainer decision
        # (rubber-stamped approvals provide no review); the release path's
        # single prod-approval in build-release.yml is the only environment
        # gate, and no other workflow may quietly reintroduce one.
        self.assertNotIn("standalone-approval", packages)
        self.assertEqual(packages.count("environment: release-publish"), 0)
        self.assertEqual(
            workflow("update-try-valkey.yml").count("environment: release-publish"), 0
        )

    def test_standalone_package_publication_refuses_release_candidates(self) -> None:
        # With the standalone approval gate gone, the GA-only policy for the
        # production package repository is enforcement in code, not review:
        # a direct dispatch must not be the one entry point that can put a
        # prerelease in front of package users.
        packages = workflow("packages.yml")
        self.assertIn(
            "refusing to publish release candidate", packages
        )
        self.assertIn('"$EVENT_NAME" == "workflow_dispatch" && "$PUBLISH" == "true"', packages)

    def test_package_publisher_imports_rpm_key_with_privilege(self) -> None:
        script = Path("scripts/publish-to-s3.sh").read_text(encoding="utf-8")
        self.assertIn("sudo rpm --import /tmp/gpg-key-valkey.asc", script)
        self.assertNotIn("\nrpm --import /tmp/gpg-key-valkey.asc", script)

    def test_python_jobs_use_a_supported_runtime(self) -> None:
        tests = workflow("tests.yml")
        try_valkey = workflow("update-try-valkey.yml")
        setup_python = (
            "actions/setup-python@6d4fd22b20465ccc0f7354476588e8df7c9ca0e0"
        )
        self.assertIn("runs-on: ubuntu-latest", tests)
        self.assertIn('python-version: "3.11"', tests)
        self.assertIn(setup_python, tests)
        self.assertIn("runs-on: ubuntu-latest", try_valkey)
        self.assertIn("python-version: '3.11'", try_valkey)
        self.assertIn(setup_python, try_valkey)

    def test_every_production_publisher_requires_main(self) -> None:
        # The removed standalone-approval jobs also carried a current-main SHA
        # check, and dropping them dropped that control: workflow_dispatch runs
        # the workflow file from the ref it selects, so without a main
        # requirement a branch carrying an edited publish step could write the
        # production package repository or Try Valkey bucket on the
        # dispatcher's authority alone. Each production-writing job must state
        # the requirement in its own `if:`; inheriting it through `needs:` is
        # not a substitute, because success() with a skipped dependency is
        # subtle enough to get wrong.
        for name, jobs in (
            ("packages.yml", ("publish-to-s3", "deploy-pages")),
            ("update-try-valkey.yml", ("upload-try-valkey",)),
        ):
            doc = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
            for job in jobs:
                condition = str((doc["jobs"][job] or {}).get("if", ""))
                self.assertIn(
                    "github.ref == 'refs/heads/main'",
                    condition,
                    f"{name}:{job} writes production without requiring main",
                )

    def test_every_aws_role_job_uses_the_release_aws_environment(self) -> None:
        # The AWS role's trust policy names the release-aws environment's OIDC
        # subject, so every job that assumes the role must declare that
        # environment. release-publish stays the only approval gate.
        for name, jobs in (
            ("call-build-linux-archives.yml", ("publish-valkey",)),
            ("packages.yml", ("publish-to-s3", "deploy-pages")),
            ("update-try-valkey.yml", ("upload-try-valkey",)),
        ):
            doc = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
            for job in jobs:
                self.assertEqual(
                    doc["jobs"][job].get("environment"),
                    "release-aws",
                    f"{name}:{job} assumes the AWS role outside release-aws",
                )

    def test_eol_debian_build_and_test_use_immutable_package_snapshot(self) -> None:
        platforms = json.loads(
            Path(".github/package-platforms.json").read_text(encoding="utf-8")
        )
        # No platform needs a snapshot right now, but any that opts in must
        # pin an exact, immutable timestamp.
        for platform in platforms["deb"]["platform"]:
            if "apt_snapshot" in platform:
                self.assertRegex(platform["apt_snapshot"], r"^\d{8}T\d{6}Z$")

        workflow_text = workflow("packages.yml")
        self.assertIn(
            "APT_SNAPSHOT: ${{ matrix.platform.apt_snapshot || '' }}", workflow_text
        )
        self.assertIn('-e APT_SNAPSHOT="$APT_SNAPSHOT"', workflow_text)
        # Matrix values reach the shell through step env, never interpolated
        # into shell source.
        self.assertNotIn('-e APT_SNAPSHOT="${{', workflow_text)
        self.assertIn(
            "snapshot.debian.org/archive/debian/${APT_SNAPSHOT}", workflow_text
        )
        # apt-get update and install must be separate commands: set -e does
        # not fire when the left operand of && fails, which would commit a
        # systemd-less image that only breaks at /sbin/init.
        self.assertNotIn("apt-get update && apt-get install", workflow_text)
        self.assertIn("apt-get update\n", workflow_text)
        self.assertIn("apt-get install -y systemd systemd-sysv", workflow_text)

        script = Path("scripts/build-deb.sh").read_text(encoding="utf-8")
        self.assertIn("snapshot.debian.org/archive/debian/${APT_SNAPSHOT}", script)
        self.assertIn(
            "snapshot.debian.org/archive/debian-security/${APT_SNAPSHOT}", script
        )
        self.assertIn("check-valid-until=no", script)

    def test_downstream_prs_notify_the_production_approver_once(self) -> None:
        build = workflow("build-release.yml")
        self.assertIn("release_owner: ${{ steps.approver.outputs.login }}", build)
        # The notification is reconciled on every run that has a PR, guarded
        # by an idempotence marker: gating on pull-request-operation ==
        # 'created' meant a comment that failed after PR creation was never
        # retried, because the rerun sees the PR as 'updated'.
        for name in (
            "update-valkey-container.yml",
            "update-valkey-doc.yml",
            "update-valkey-helm.yml",
            "update-valkey-website.yml",
        ):
            text = workflow(name)
            self.assertNotIn("pull-request-operation == 'created'", text, name)
            self.assertIn("steps.create-pr.outputs.pull-request-number != ''", text, name)
            self.assertIn("<!-- release-owner-notification -->", text, name)
            # The body is built with printf: a body continued on an indented
            # YAML line renders as a Markdown code block and the @mention
            # never pings.
            self.assertIn("BODY=$(printf", text, name)
            # Restored from the pre-reconcile version of this test: the
            # approval identity must still flow to every downstream PR.
            self.assertIn("release_owner:", workflow("build-release.yml"))
            self.assertIn("RELEASE_OWNER: ${{ inputs.release_owner }}", text, name)
        # apt keeps prior patches in the index only with --multiversion.
        self.assertIn(
            "dpkg-scanpackages --multiversion",
            Path("scripts/publish-to-s3.sh").read_text(encoding="utf-8"),
        )

    def test_deb_release_file_names_the_flat_distribution(self) -> None:
        # The repo is flat ("deb <uri> <arch>/"): apt warns "Conflicting
        # distribution" unless Suite matches <arch>. Codename, Origin and
        # Label must stay unset: adding them to a published repo makes apt
        # refuse to update ("changed its 'Codename' value from '' to ...").
        script = Path("scripts/publish-to-s3.sh").read_text(encoding="utf-8")
        match = re.search(r"^generate_release\(\) \{\n.*?^\}\n", script, re.M | re.S)
        self.assertIsNotNone(match)
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "Packages").write_text("Package: valkey\n", encoding="utf-8")
            release = subprocess.run(
                ["bash", "-c", match.group(0) + 'generate_release "$1" arm64', "_", tmp],
                check=True, capture_output=True, text=True,
            ).stdout
        fields = dict(
            line.split(": ", 1) for line in release.splitlines() if not line.startswith(" ") and ": " in line
        )
        self.assertEqual(fields.get("Suite"), "arm64")
        self.assertEqual(fields.get("Architecture"), "arm64")
        for field in ("Codename", "Origin", "Label"):
            self.assertNotIn(field, fields)
        self.assertIn(" Packages\n", release)

    def test_packages_link_the_bundled_jemalloc(self) -> None:
        # Active defragmentation is compiled in only with Valkey's bundled
        # jemalloc (src/allocator_defrag.h): a package linked against the
        # distribution's libjemalloc refuses "CONFIG SET activedefrag yes".
        packaging = Path("packaging")
        for path in sorted(packaging.rglob("*")):
            if not path.is_file() or "changelog" in path.name:
                continue
            text = path.read_text(encoding="utf-8", errors="replace")
            self.assertNotIn("USE_SYSTEM_JEMALLOC", text, str(path))
            self.assertNotIn("libjemalloc-dev", text, str(path))
            self.assertNotIn("jemalloc-devel", text, str(path))
        rules = [p for p in packaging.rglob("rules*") if p.parent.name == "debian"]
        self.assertTrue(rules)
        for path in rules:
            text = path.read_text(encoding="utf-8")
            # jemalloc fixes its page size at build time: arm64 kernels may
            # use 64K pages.
            self.assertIn("JEMALLOC_CONFIGURE_OPTS=--with-lg-page=16", text, str(path))
            self.assertIn("$(JEMALLOC_OPTS)", text, str(path))
        for path in packaging.rglob("valkey.spec*"):
            text = path.read_text(encoding="utf-8")
            self.assertIn("--with-lg-page=16", text, str(path))
            self.assertIn("Provides:       bundled(jemalloc)", text, str(path))

    def test_helm_update_is_reviewable_and_cannot_publish_a_chart(self) -> None:
        text = workflow("update-valkey-helm.yml")
        self.assertIn("draft: true", text)
        self.assertIn("permission-pull-requests: write", text)
        self.assertNotIn("packages/helm", text)
        self.assertNotIn("docker/build-push-action", text)


if __name__ == "__main__":
    unittest.main()


class TestPermissionMesh(unittest.TestCase):
    """Every reusable-workflow call must satisfy GitHub's permission validator.

    GitHub validates a called workflow's job `permissions:` blocks against the
    CALLER JOB's effective permissions at run startup - including jobs whose
    `if:` would skip them, and transitively through nested calls. A violation
    is a startup_failure in production (this broke the 9.2.0-rc1 builds until
    the callers granted the actions:read their approval jobs declared). This
    test enforces the same subset rule statically so the break happens in CI.
    """

    _RANK = {"none": 0, "read": 1, "write": 2}
    # Every GITHUB_TOKEN scope with the levels it actually supports. The
    # shorthands expand against THIS table rather than a uniform "read"/"write"
    # for all: id-token has no read level, so read-all leaves it none, and a
    # scope missing from the table would make a real request invisible.
    _SCOPES = {
        "actions": ("read", "write"),
        "attestations": ("read", "write"),
        "checks": ("read", "write"),
        "contents": ("read", "write"),
        "deployments": ("read", "write"),
        "discussions": ("read", "write"),
        "id-token": ("write",),
        "issues": ("read", "write"),
        "models": ("read",),
        "packages": ("read", "write"),
        "pages": ("read", "write"),
        "pull-requests": ("read", "write"),
        "repository-projects": ("read", "write"),
        "security-events": ("read", "write"),
        "statuses": ("read", "write"),
    }

    @classmethod
    def _shorthand(cls, level):
        """Expand read-all / write-all against each scope's supported levels."""
        out = {}
        for scope, supported in cls._SCOPES.items():
            if level in supported:
                out[scope] = level
            elif level == "write" and "write" not in supported:
                out[scope] = supported[-1]
        return out

    @classmethod
    def _norm(cls, perms):
        if perms is None:
            return None
        if perms == "read-all":
            return cls._shorthand("read")
        if perms == "write-all":
            return cls._shorthand("write")
        return dict(perms or {})

    @classmethod
    def _load(cls):
        # Both extensions: GitHub accepts .yaml, so globbing only .yml would
        # let a .yaml workflow escape every check in this class.
        workflows = {}
        paths = sorted(WORKFLOWS.glob("*.yml")) + sorted(WORKFLOWS.glob("*.yaml"))
        for path in paths:
            doc = yaml.safe_load(path.read_text())
            wf_perms = cls._norm(doc.get("permissions"))
            jobs = {}
            for name, job in (doc.get("jobs") or {}).items():
                own = cls._norm(job.get("permissions"))
                jobs[name] = {
                    "own": own,
                    "effective": own if own is not None else wf_perms,
                    "uses": job.get("uses"),
                }
            workflows[path.name] = {"wf_perms": wf_perms, "jobs": jobs}
        return workflows

    @staticmethod
    def _local_target(uses):
        """The workflow filename a local `uses:` refers to, else None.

        Local calls are `./.github/workflows/<file>`; anything else is a call
        into another repository, which this class refuses rather than skips.
        """
        if not uses:
            return None
        if uses.startswith("./"):
            return uses.rsplit("/", 1)[-1]
        return None

    @classmethod
    def _requirements(cls, workflows, wf_name, chain):
        """Every permission request in wf_name and its nested local calls."""
        reqs = []
        wf = workflows[wf_name]
        for jname, job in wf["jobs"].items():
            label = f"{wf_name}:{jname}"
            req = job["own"] if job["own"] is not None else wf["wf_perms"]
            reqs.append((label, req or {}))
            nested = cls._local_target(job["uses"])
            if nested and nested in workflows:
                if nested in chain:
                    # A cycle is an invalid call graph, not something to
                    # quietly stop walking: name the chain instead.
                    raise AssertionError(
                        "reusable workflow call cycle: "
                        + " -> ".join(chain + [nested])
                    )
                reqs.extend(cls._requirements(workflows, nested, chain + [nested]))
        return reqs

    def test_every_local_call_satisfies_the_permission_validator(self) -> None:
        workflows = self._load()
        violations = []
        edges = 0
        for wname, wf in workflows.items():
            for jname, job in wf["jobs"].items():
                called = self._local_target(job["uses"])
                if called is None:
                    continue
                self.assertIn(called, workflows, f"{wname}:{jname} calls missing {called}")
                edges += 1
                cap = job["effective"] or {}
                for label, req in self._requirements(workflows, called, [called]):
                    for scope, level in req.items():
                        have = cap.get(scope, "none")
                        if self._RANK.get(have, 0) < self._RANK.get(level, 0):
                            violations.append(
                                f"{wname}:{jname} -> {label}: needs {scope}:{level}, "
                                f"caller grants {scope}:{have} (startup_failure in prod)"
                            )
        self.assertGreater(edges, 0, "no call edges found; the mesh test is not testing anything")
        self.assertEqual(violations, [])

    def test_no_reusable_workflow_is_called_from_another_repository(self) -> None:
        # GitHub applies the same permission ceiling to an external reusable
        # workflow, but its job blocks are not in this repository, so the
        # subset rule above cannot be checked for one. Rather than skip such
        # an edge and keep the outage class alive unnoticed, refuse it: an
        # intentional external call is a deliberate change to this list with
        # its permission contract reviewed at the same time.
        workflows = self._load()
        external = [
            f"{wname}:{jname} -> {job['uses']}"
            for wname, wf in workflows.items()
            for jname, job in wf["jobs"].items()
            if job["uses"] and self._local_target(job["uses"]) is None
        ]
        self.assertEqual(external, [])

    def test_no_job_relies_on_the_implicit_repository_default(self) -> None:
        # A job with neither its own nor a workflow-level permissions block
        # gets whatever the repository settings say, which nobody reviews in
        # a PR. Every job must resolve to an explicit, reviewed grant.
        workflows = self._load()
        implicit = [
            f"{wname}:{jname}"
            for wname, wf in workflows.items()
            for jname, job in wf["jobs"].items()
            if job["effective"] is None
        ]
        self.assertEqual(implicit, [])
