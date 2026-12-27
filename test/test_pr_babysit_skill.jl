using Test

const REPOSITORY_ROOT = normpath(joinpath(@__DIR__, ".."))
const PR_BABYSIT_SKILL_PATH = joinpath(@__DIR__, "..", ".agents", "skills", "pr-babysit", "SKILL.md")

@testset "Agent instructions and project skills have one canonical source" begin
    @test isfile(joinpath(REPOSITORY_ROOT, "AGENTS.md"))
    @test !ispath(joinpath(REPOSITORY_ROOT, "CLAUDE.md"))

    for skill_name in ("pr-babysit", "release-rustcall")
        canonical = joinpath(REPOSITORY_ROOT, ".agents", "skills", skill_name, "SKILL.md")
        compatibility = joinpath(REPOSITORY_ROOT, ".claude", "skills", skill_name)
        expected_target = "../../.agents/skills/$skill_name"
        @test isfile(canonical)
        if islink(compatibility)
            # Windows returns native separators even for a Git link stored with slashes.
            @test normpath(readlink(compatibility)) == normpath(expected_target)
            @test realpath(canonical) == realpath(joinpath(compatibility, "SKILL.md"))
        else
            # Git checks a symlink out as a plain file containing its target when
            # core.symlinks=false (notably on some Windows installations).
            @test isfile(compatibility)
            @test read(compatibility, String) == expected_target
        end
    end

    @test !occursin("CLAUDE.md", read(PR_BABYSIT_SKILL_PATH, String))
end

@testset "PR babysit skill review and log-search guidance" begin
    # Windows checkouts may expose CRLF even though the committed skill uses LF.
    skill = replace(read(PR_BABYSIT_SKILL_PATH, String), "\r\n" => "\n")

    @test occursin("Wait until the requested Codex review for `HEAD_SHA` is complete", skill)
    @test occursin("A missing result or a `Running` status is pending", skill)
    @test occursin("check or review is pending or unavailable", skill)
    @test occursin("end this pass as pending", skill)
    @test occursin("without\nediting.", skill)
    @test occursin("rerun the check-runs query for `HEAD_SHA`", skill)
    @test occursin("All check runs for\n`HEAD_SHA` must be complete.", skill)

    head_sha_capture = findfirst(
        raw"HEAD_SHA=$(gh pr view <PR> --json headRefOid --jq .headRefOid)", skill)
    sha_specific_checks = findfirst(
        raw"gh api --method GET repos/<OWNER>/<REPO>/commits/$HEAD_SHA/check-runs", skill)
    @test head_sha_capture !== nothing
    @test sha_specific_checks !== nothing
    if head_sha_capture !== nothing && sha_specific_checks !== nothing
        @test first(head_sha_capture) < first(sha_specific_checks)
    end

    @test occursin("If any check is queued or in progress, note it and end this pass as pending", skill)
    @test occursin("Use one commit per logical fix, then\npush those commits together once the whole round is addressed.", skill)

    @test occursin(
        r"gh api --method GET repos/<OWNER>/<REPO>/commits/\$HEAD_SHA/check-runs \\\n\s+-f per_page=100",
        skill,
    )
    @test occursin(
        "For each completed check whose conclusion is not `success`, `neutral`, or\n`skipped`,",
        skill,
    )
    @test occursin("add it to the blocking-results ledger and collect logs where\navailable.", skill)
    @test occursin("An unsuccessful conclusion remains\nan actionable CI finding even when no log is available", skill)
    for conclusion in (
        "failure",
        "timed_out",
        "startup_failure",
        "action_required",
        "cancelled",
        "stale",
    )
        @test occursin(string("`", conclusion, "`"), skill)
    end

    command = match(r"(?m)^rg -n -e \"([^\"]+)\" /tmp/job\.log \| head$", skill)
    @test command !== nothing

    if command !== nothing
        pattern = command.captures[1]
        diagnostic = Regex(pattern)
        log_lines = [
            "all tests passed",
            "Test Failed: sample case",
            "Error During Test at test/example.jl:1",
            "ERROR: build failed",
            "error[E123]: missing symbol",
        ]
        @test findall(line -> occursin(diagnostic, line), log_lines) == [2, 3, 4, 5]

        # Exercise the exact ripgrep flags when rg is available on this host.
        rg = Sys.which("rg")
        if rg !== nothing
            mktempdir() do dir
                log_path = joinpath(dir, "job.log")
                write(log_path, join(log_lines, "\n") * "\n")
                matches = read(`$rg -n -e $pattern $log_path`, String)
                @test split(chomp(matches), '\n') == [
                    "2:Test Failed: sample case",
                    "3:Error During Test at test/example.jl:1",
                    "4:ERROR: build failed",
                    "5:error[E123]: missing symbol",
                ]
            end
        end
    end
end

@testset "PR checks, threads and reviews cover all pages" begin
    skill = read(PR_BABYSIT_SKILL_PATH, String)
    @test occursin(r"check-runs\s*\\\s*-f per_page=100 --paginate", skill)
    @test occursin("gh api graphql --paginate", skill)
    @test occursin(raw"reviewThreads(first:100,after:$endCursor)", skill)
    @test occursin("pageInfo{hasNextPage endCursor}", skill)
    @test occursin(r"gh api --paginate [^\n]+/reviews", skill)
end
