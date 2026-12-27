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
        instructions = read(canonical, String)
        @test !occursin("CLAUDE.md", instructions)
        @test occursin("](../../../AGENTS.md)", instructions)
        # Check repository paths and the bundled scripts, ignoring URL anchors.
        for link in eachmatch(r"\]\(((?:\.\./|scripts/)[^#)\s]+)", instructions)
            @test isfile(normpath(dirname(canonical), link.captures[1]))
        end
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
end

@testset "PR status helper and log search" begin
    # Keep the CLI and skill linked. The offline GitHub tests in
    # scripts/test_pr_status.py exercise pagination, verdicts and head changes.
    skill = replace(read(PR_BABYSIT_SKILL_PATH, String), "\r\n" => "\n")
    helper = "scripts/pr_status.py"
    @test occursin("]($helper)", skill)
    @test isfile(joinpath(dirname(PR_BABYSIT_SKILL_PATH), helper))
    @test occursin(raw"python3 .agents/skills/pr-babysit/scripts/pr_status.py \"$PR\"", skill)

    command = match(r"""(?m)^rg -n -e "([^"]+)" "\$log" \| head$""", skill)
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
