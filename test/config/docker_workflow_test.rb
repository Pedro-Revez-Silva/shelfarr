# frozen_string_literal: true

require "test_helper"
require "json"
require "yaml"

class DockerWorkflowTest < ActiveSupport::TestCase
  setup do
    @workflow = YAML.safe_load_file(
      Rails.root.join(".github/workflows/docker.yml"),
      aliases: true
    )
    @triggers = @workflow["on"] || @workflow.fetch(true)
    @jobs = @workflow.fetch("jobs")
  end

  test "release runs weekly or manually from v2 and skips it when it is unchanged" do
    refute @triggers.key?("push")
    refute @triggers.key?("pull_request")
    assert @triggers.key?("workflow_dispatch")
    assert_equal [ "17 4 * * 1" ], @triggers.fetch("schedule").pluck("cron")

    plan_job = @jobs.fetch("plan")
    checkout = plan_job.fetch("steps").find { |step| step["name"] == "Checkout v2" }
    planner = plan_job.fetch("steps").find { |step| step["name"] == "Plan release" }.fetch("run")

    assert_equal "v2", checkout.dig("with", "ref")
    assert_equal "v2", @workflow.dig("env", "RELEASE_BRANCH")
    assert_equal "read", plan_job.dig("permissions", "contents")
    assert_includes planner, "git fetch origin v2 --tags --force"
    assert_includes planner, 'bin/release-plan > "${plan_file}"'
    assert_includes planner, 'cat "${plan_file}" >> "${GITHUB_OUTPUT}"'
    assert_equal "weekly-release-v2", @workflow.dig("concurrency", "group")
    assert_equal false, @workflow.dig("concurrency", "cancel-in-progress")
  end

  test "release images go to the separate v2 packages and never move the Shelfarr 1.x images or latest release" do
    environment = @workflow.fetch("env")
    docker_steps = @jobs.fetch("docker").fetch("steps")
    images = docker_steps.filter_map { |step| step.dig("with", "images") }
    release_run = @jobs.fetch("publish-release").fetch("steps").find do |step|
      step["name"] == "Create tag and GitHub release after paired images"
    end.fetch("run")
    verification = @jobs.fetch("publish-release").fetch("steps").find do |step|
      step["name"] == "Verify release tag and release target"
    end.fetch("run")

    assert_equal "${{ github.repository }}-v2", environment.fetch("IMAGE_NAME")
    assert_equal "${{ github.repository }}-v2-libation", environment.fetch("LIBATION_COMPANION_IMAGE_NAME")
    assert_equal 4, images.size
    assert images.all? { |image| image.end_with?("${{ env.IMAGE_NAME }}", "${{ env.LIBATION_COMPANION_IMAGE_NAME }}") }
    assert_includes release_run, "stable:false:false:latest) release_flags=(--latest=false) ;;"
    assert_includes release_run, "beta:true:false:beta) release_flags=(--prerelease --latest=false) ;;"
    assert_no_match(/release_flags=\(--latest\)/, release_run)
    assert_no_match(/--latest(?!=false)/, release_run)
    assert_includes verification, '"${latest_tag}" == "${RELEASE_TAG}" || "${latest_tag}" == v2-*'
    assert_includes verification, "releases/latest"
    refute_includes verification, "|| true"
  end

  test "prerelease notes open with an early beta warning that points to the stable Shelfarr 1.x release" do
    release_run = @jobs.fetch("publish-release").fetch("steps").find do |step|
      step["name"] == "Create tag and GitHub release after paired images"
    end.fetch("run")
    warning = release_run.index('if [[ "${PRERELEASE}" == true ]]; then')

    assert warning, "the publish step should branch on PRERELEASE"
    assert_operator warning, :<, release_run.index('if [[ "${CHANNEL}" == beta ]]; then')
    assert_includes release_run, "echo '> [!WARNING]'"
    assert_includes release_run, "**Early beta / test release of Shelfarr 2.0.**"
    assert_includes release_run, "expect bugs, rough edges and breaking changes between builds"
    assert_includes release_run, "Back up \\`/rails/storage\\` before upgrading."
    assert_includes release_run, 'stable_image="ghcr.io/${GITHUB_REPOSITORY,,}"'
    assert_includes release_run, "stay on Shelfarr 1.x: the \\`main\\` branch and the \\`${stable_image}:latest\\` image."
  end

  test "pushes to v2 run the same CI as main" do
    %w[ci.yml native-consumer.yml].each do |filename|
      workflow = YAML.safe_load_file(Rails.root.join(".github/workflows", filename), aliases: true)
      triggers = workflow["on"] || workflow.fetch(true)

      assert_includes triggers.dig("push", "branches"), "v2", filename
      assert_includes triggers.dig("push", "branches"), "main", filename
    end
  end

  test "calendar versioning does not derive a bump from commit messages" do
    workflow_source = Rails.root.join(".github/workflows/docker.yml").read
    planner = @jobs.fetch("plan").fetch("steps").find do |step|
      step["name"] == "Plan release"
    end.fetch("run")

    refute_includes workflow_source, "github-tag-action"
    refute_includes workflow_source, "default_bump"
    refute_includes workflow_source, "new_version"
    refute_includes workflow_source, "new_tag"
    refute_includes planner, "git log"
  end

  test "release waits for full validation, architecture contracts, and paired Docker images" do
    validation_commands = @jobs.fetch("validate").fetch("steps").filter_map { |step| step["run"] }
    filesystem_job = @jobs.fetch("filesystem-contracts")
    filesystem_commands = filesystem_job.fetch("steps").filter_map { |step| step["run"] }

    assert validation_commands.any? { |command| command.include?("bin/quality push") }
    assert validation_commands.any? { |command| command.include?("bin/bundler-audit --update") }
    assert_equal "ubuntu-latest", @jobs.dig("validate", "runs-on")
    assert filesystem_commands.any? { |command| command.include?("cifs-utils") }
    assert filesystem_commands.any? { |command| command.include?("cifs-smoke.sh") }
    assert_equal %w[ubuntu-latest ubuntu-24.04-arm],
      filesystem_job.dig("strategy", "matrix", "runner")

    docker_job = @jobs.fetch("docker")
    assert_equal %w[plan validate filesystem-contracts], docker_job.fetch("needs")
    assert_includes docker_job.fetch("if"), "needs.plan.outputs.should_release == 'true'"

    docker_steps = docker_job.fetch("steps")
    candidate_steps = docker_steps.select { |step| step["name"]&.match?(/Build .* candidate\z/) }
    promotion_steps = docker_steps.select { |step| step["name"]&.start_with?("Promote exact ") }
    assert_equal 2, candidate_steps.size
    assert_equal 2, promotion_steps.size
    assert candidate_steps.all? { |step| step.dig("with", "push") == true }
    assert promotion_steps.none? { |step| step.key?("if") }
    assert promotion_steps.all? { |step| step.fetch("run").include?("docker buildx imagetools create") }
    assert promotion_steps.all? { |step| step.dig("env", "CANDIDATE_DIGEST").include?("outputs.digest") }

    last_candidate_index = candidate_steps.map { |step| docker_steps.index(step) }.max
    first_promotion_index = promotion_steps.map { |step| docker_steps.index(step) }.min
    assert_operator first_promotion_index, :>, last_candidate_index,
      "no stable image tag may move until both exact paired candidates build"
    visibility_gate = docker_steps.index { |step| step["name"] == "Verify both candidates are anonymously pullable" }
    assert visibility_gate, "the docker job must verify that both candidates are public before promoting them"
    assert_operator visibility_gate, :>, last_candidate_index, "the visibility gate checks the pushed candidates"
    assert_operator visibility_gate, :<, first_promotion_index, "no image tag may move before both packages are public"
    gate = docker_steps.fetch(visibility_gate)
    assert_not gate.key?("if")
    assert_not gate.key?("continue-on-error")
    assert_equal({ "SHELFARR_DIGEST" => "${{ steps.shelfarr_candidate.outputs.digest }}",
      "COMPANION_DIGEST" => "${{ steps.libation_candidate.outputs.digest }}" },
      gate.fetch("env").slice("SHELFARR_DIGEST", "COMPANION_DIGEST"))
    assert_includes gate.fetch("run"), 'verify_public "${IMAGE_NAME}" "${SHELFARR_DIGEST}"'
    assert_includes gate.fetch("run"), 'verify_public "${LIBATION_COMPANION_IMAGE_NAME}" "${COMPANION_DIGEST}"'
    assert_equal "Promote exact Libation companion candidate", promotion_steps.first.fetch("name")
    assert_equal "Promote exact Shelfarr candidate", promotion_steps.last.fetch("name")

    release_job = @jobs.fetch("publish-release")
    assert_equal %w[plan validate docker], release_job.fetch("needs")
    assert_equal "write", release_job.dig("permissions", "contents")
    release_step = release_job.fetch("steps").find do |step|
      step["name"] == "Create tag and GitHub release after paired images"
    end
    tag_verification_step = release_job.fetch("steps").find do |step|
      step["name"] == "Verify release tag and release target"
    end
    assert_includes release_step.fetch("run"), 'gh release create "${TAG}"'
    assert_includes release_step.fetch("run"), '--target "${HEAD_SHA}"'
    assert_includes tag_verification_step.fetch("run"), "git/ref/tags/${RELEASE_TAG}"
    assert_includes tag_verification_step.fetch("run"), 'test "${tag_commit}" = "${HEAD_SHA}"'
    assert_includes tag_verification_step.fetch("run"), "gh release view"

    refute @jobs.values.flat_map { |job| job.fetch("steps", []) }.any? { |step|
      step["uses"]&.start_with?("softprops/action-gh-release@")
    }
  end

  test "release validation builds the web preview with CI's Bun before the Rails quality gate" do
    ci_jobs = YAML.safe_load_file(Rails.root.join(".github/workflows/ci.yml"), aliases: true).fetch("jobs")
    steps = @jobs.fetch("validate").fetch("steps")
    bun = steps.index { |step| step["uses"]&.start_with?("oven-sh/setup-bun@") }
    build = steps.index { |step| step["working-directory"] == "apps/web" && step["run"]&.include?("bun run build") }
    quality = steps.index { |step| step["run"]&.include?("bin/quality push") }

    %w[web-preview lint test system-tests].each do |job_name|
      ci_bun = ci_jobs.fetch(job_name).fetch("steps").find { |step| step["uses"]&.start_with?("oven-sh/setup-bun@") }
      assert_equal ci_bun.slice("uses", "with"), steps.fetch(bun).slice("uses", "with"), job_name
    end
    assert_includes steps.fetch(build).fetch("run"), "bun install --frozen-lockfile"
    assert_operator bun, :<, build
    assert_operator build, :<, quality
  end

  test "every release job uses the commit selected by the planner" do
    %w[validate filesystem-contracts docker publish-release].each do |job_name|
      steps = @jobs.fetch(job_name).fetch("steps")
      checkout = steps.find { |step| step["name"] == "Checkout planned commit" }
      ref = checkout.dig("with", "ref")
      if ref == "v2"
        pin = steps.find { |step| step["name"] == "Pin planned v2 commit" }
        assert pin, "#{job_name} must pin the planned v2 commit after checking out v2"
        assert_equal "${{ needs.plan.outputs.head_sha }}", pin.dig("env", "HEAD_SHA")
        assert_includes pin.fetch("run"), 'git merge-base --is-ancestor "${HEAD_SHA}" HEAD'
        assert_includes pin.fetch("run"), 'git checkout --detach "${HEAD_SHA}"'
      else
        assert_equal "${{ needs.plan.outputs.head_sha }}", ref
      end
    end
  end

  test "all workflow actions use immutable commit references" do
    %w[ci.yml docker.yml native-consumer.yml pr-authorization.yml].each do |filename|
      workflow = YAML.safe_load_file(
        Rails.root.join(".github/workflows", filename),
        aliases: true
      )

      workflow.fetch("jobs").each_value do |job|
        job.fetch("steps", []).each do |step|
          reference = step["uses"]
          next if reference.blank? || reference.start_with?("./")

          assert_match %r{\A[^@]+@[0-9a-f]{40}\z}, reference,
            "#{filename} must pin #{reference.inspect} to a full commit SHA"
        end
      end
    end
  end

  test "companion validation uses locked dependencies and formatting" do
    validation_steps = @jobs.fetch("validate").fetch("steps")
    commands = validation_steps.filter_map { |step| step["run"] }
    setup_step = validation_steps.find { |step| step["name"] == "Set up .NET for companion tests" }

    assert commands.any? { |command| command.include?("dotnet restore") && command.include?("--locked-mode") }
    assert commands.any? { |command| command.include?("dotnet format") && command.include?("--verify-no-changes") }
    assert commands.any? { |command| command.include?("dotnet test") && command.include?("--no-restore") }
    assert_equal "10.0.404", setup_step.dig("with", "dotnet-version")
  end

  test "pull request CI keeps companion and container validation without publishing" do
    workflow = YAML.safe_load_file(
      Rails.root.join(".github/workflows/ci.yml"),
      aliases: true
    )
    jobs = workflow.fetch("jobs")
    companion_commands = jobs.fetch("companion").fetch("steps").filter_map { |step| step["run"] }
    filesystem_commands = jobs.fetch("filesystem-contracts").fetch("steps").filter_map { |step| step["run"] }
    container_build = jobs.fetch("container").fetch("steps").find do |step|
      step["name"] == "Build Shelfarr image"
    end

    assert_equal "ci-${{ github.workflow }}-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}",
      workflow.dig("concurrency", "group")
    assert_equal "${{ github.event_name == 'pull_request' }}", workflow.dig("concurrency", "cancel-in-progress")

    upload_coverage = jobs.fetch("test").fetch("steps").find { |step| step["name"] == "Upload shard coverage" }
    assert_equal true, upload_coverage.dig("with", "include-hidden-files")
    assert_equal "coverage/.resultset.json", upload_coverage.dig("with", "path")
    assert_equal "error", upload_coverage.dig("with", "if-no-files-found")

    %w[web-preview lint test system-tests].each do |job_name|
      cache_step = jobs.fetch(job_name).fetch("steps").find { |step| step["name"] == "Cache built web preview" }
      assert_equal "app/assets/builds/web", cache_step.dig("with", "path"), job_name
    end

    detect_run = jobs.fetch("changes").fetch("steps").find { |step| step["id"] == "detect" }.fetch("run")
    assert_includes detect_run, "git diff --no-renames -z --name-only HEAD^1 HEAD"
    assert_includes detect_run, "ruby bin/ci-changes --null"

    assert_equal [ 1, 2 ], jobs.dig("test", "strategy", "matrix", "shard")
    assert_equal [ 1, 2 ], jobs.dig("system-tests", "strategy", "matrix", "shard")
    assert_includes jobs.fetch("coverage").fetch("needs"), "test"
    assert jobs.fetch("lint").fetch("steps").filter_map { |step| step["run"] }.any? { |command| command.include?("bin/quality lint") }
    assert jobs.fetch("coverage").fetch("steps").filter_map { |step| step["run"] }.any? { |command| command.include?("bin/quality collate-coverage --expected 2") }

    assert companion_commands.any? { |command| command.include?("dotnet restore") && command.include?("--locked-mode") }
    assert companion_commands.any? { |command| command.include?("dotnet format") && command.include?("--verify-no-changes") }
    assert companion_commands.any? { |command| command.include?("dotnet test") && command.include?("--no-restore") }
    assert companion_commands.any? { |command| command.include?("container-smoke.sh") }
    assert filesystem_commands.any? { |command| command.include?("cifs-utils") }
    assert filesystem_commands.any? { |command| command.include?("cifs-smoke.sh") }
    assert_equal [ "changes" ], jobs.fetch("filesystem-contracts").fetch("needs")
    assert_includes jobs.dig("filesystem-contracts", "strategy", "matrix", "runner"), "ubuntu-24.04-arm"
    assert_includes jobs.fetch("container").fetch("needs"), "filesystem-contracts"
    assert_includes jobs.fetch("container").fetch("needs"), "coverage"
    assert_includes jobs.fetch("container").fetch("needs"), "lint"
    assert_includes jobs.fetch("container").fetch("needs"), "system-tests"
    assert_equal false, container_build.dig("with", "push")
    assert_includes container_build.dig("with", "cache-from"),
      "scope=shelfarr-${{ github.event_name == 'pull_request' && github.base_ref || github.ref_name }}"
  end

  test "native consumer workflow triggers only on native paths and gates Android and iOS independently" do
    workflow = YAML.safe_load_file(
      Rails.root.join(".github/workflows/native-consumer.yml"),
      aliases: true
    )
    triggers = workflow["on"] || workflow.fetch(true)
    jobs = workflow.fetch("jobs")

    %w[pull_request push].each do |event|
      paths = triggers.dig(event, "paths")
      refute_includes paths, "apps/**"
      assert_includes paths, "apps/android/**"
      assert_includes paths, "apps/ios/**"
      assert_includes paths, "apps/design/**"
      assert_includes paths, "apps/scripts/**"
      assert_includes paths, "bin/ci-changes"
    end

    assert_equal "native-consumer-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}",
      workflow.dig("concurrency", "group")
    assert_equal "${{ github.event_name == 'pull_request' }}", workflow.dig("concurrency", "cancel-in-progress")
    detect_run = jobs.fetch("changes").fetch("steps").find { |step| step["id"] == "detect" }.fetch("run")
    assert_includes detect_run, "git diff --no-renames -z --name-only HEAD^1 HEAD"
    assert_includes detect_run, "ruby bin/ci-changes --null"
    assert_equal [ "changes" ], jobs.fetch("android").fetch("needs")
    assert_equal [ "changes" ], jobs.fetch("ios").fetch("needs")
    assert_includes jobs.fetch("android").fetch("if"), "needs.changes.outputs.native_android == 'true'"
    assert_includes jobs.fetch("ios").fetch("if"), "needs.changes.outputs.native_ios == 'true'"
  end

  test "companion build inputs and upstream source are immutable" do
    dockerfile = Rails.root.join("services/libation_companion/Dockerfile").read
    notice = Rails.root.join("services/libation_companion/THIRD_PARTY_NOTICES.md").read
    sdk = JSON.parse(Rails.root.join("services/libation_companion/global.json").read)
    packaged_license = Rails.root.join(
      "services/libation_companion/LICENSES/Libation-GPL-3.0.txt"
    ).binread

    assert dockerfile.start_with?(
      "# syntax=docker/dockerfile:1.7@sha256:a57df69d0ea827fb7266491f2813635de6f17269be881f696fbfdf2d83dda33e"
    )
    assert_includes dockerfile,
      "mcr.microsoft.com/dotnet/sdk:10.0.404-noble@sha256:fe0fd4e93bd2fbb47c883b7a6369e5c8d3db8bf01cdc5981f6ee35fbdf3ff4fb"
    assert_includes dockerfile,
      "rmcrackan/libation:14.2.5@sha256:7bb47a417311d154c6691747320d0b62ce15527280ad99f0e2a85ac9a6b07e40"
    assert_includes dockerfile, "8003ae6f29ef28f057e1df994da13817dbdda670"
    assert_includes dockerfile, "Libation-14.2.5-source.tar.gz"
    assert_includes dockerfile, "c7f637fe147bb319aab5dfa337e060ed2cfea17e7ac3929297378e72a8a38fc4"
    assert_equal "10.0.404", sdk.dig("sdk", "version")
    assert_equal "disable", sdk.dig("sdk", "rollForward")
    assert_equal Rails.root.join("LICENSE").binread, packaged_license

    assert_includes notice, "Version: `14.2.5`"
    assert_includes notice,
      "Manifest digest: `sha256:7bb47a417311d154c6691747320d0b62ce15527280ad99f0e2a85ac9a6b07e40`"
    assert_includes notice, "Source commit: `8003ae6f29ef28f057e1df994da13817dbdda670`"
    assert_includes notice,
      "Source snapshot SHA-256: `c7f637fe147bb319aab5dfa337e060ed2cfea17e7ac3929297378e72a8a38fc4`"
  end

  test "release build helper images are pinned" do
    docker_steps = @jobs.fetch("docker").fetch("steps")
    qemu = docker_steps.find { |step| step["name"] == "Set up QEMU" }
    buildx = docker_steps.find { |step| step["name"] == "Set up Docker Buildx" }

    assert_match %r{\Atonistiigi/binfmt:[^@]+@sha256:[0-9a-f]{64}\z}, qemu.dig("with", "image")
    assert_equal "arm64", qemu.dig("with", "platforms")
    assert_match %r{\Aimage=moby/buildkit:[^@]+@sha256:[0-9a-f]{64}\z},
      buildx.dig("with", "driver-opts")
  end
end
