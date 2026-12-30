# SPDX-License-Identifier: MPL-2.0
# Tests for the @workflow macro and the conditions it understands.

using Test
using Dates
using MacroPower
using MacroPower: _time_is

"""Run a workflow without its messages."""
quietly(wf) = redirect_stdout(() -> run_workflow(wf), devnull)

"""The message of the error that expanding `code` gives, or `nothing`."""
function expansion_error(code)
    try
        macroexpand(@__MODULE__, Meta.parse(code))
        return nothing
    catch e
        e = e isa LoadError ? e.error : e
        return e isa ArgumentError ? e.msg : rethrow()
    end
end

@testset "@workflow macro" begin

    @testset "each trigger runs only its own action" begin
        log = Symbol[]
        wf = @workflow "pairs" begin
            when(true) -> push!(log, :a)
            when(false) -> push!(log, :b)
            when(1 + 1 == 2) -> push!(log, :c)
        end
        @test wf isa Workflow
        @test length(wf.rules) == 3
        @test isempty(log)  # defining runs nothing
        @test quietly(wf) === nothing
        @test log == [:a, :c]
    end

    @testset "every combination of triggers runs exactly the matching actions" begin
        on = falses(4)
        log = Int[]
        wf = @workflow "all" begin
            when(on[1]) -> push!(log, 1)
            when(on[2]) -> push!(log, 2)
            when(on[3]) -> push!(log, 3)
            when(on[4]) -> push!(log, 4)
        end
        for bits in 0:15
            on .= [isodd(bits >> i) for i in 0:3]
            empty!(log)
            quietly(wf)
            @test log == findall(on)
        end
    end

    @testset "conditions and actions see current values" begin
        level = 0
        seen = Int[]
        wf = @workflow "live" begin
            when(level > 3) -> push!(seen, level)
        end
        for value in 1:6
            level = value
            quietly(wf)
        end
        @test seen == [4, 5, 6]
    end

    @testset "&&, || and ! match Julia for every value" begin
        a = b = c = false
        got = false
        wf = @workflow "logic" begin
            when((a && !b) || (c && (b || !a))) -> (got = true)
        end
        for x in (false, true), y in (false, true), z in (false, true)
            a, b, c, got = x, y, z, false
            quietly(wf)
            @test got == ((x && !y) || (z && (y || !x)))
        end
        calls = 0
        touch_it() = (calls += 1; true)
        quietly(@workflow "short" begin
            when(false && touch_it()) -> nothing_to_do()
            when(true || touch_it()) -> (got = :ran)
        end)
        @test calls == 0
        @test got === :ran
    end

    @testset "forms" begin
        log = Any[]
        name = "computed"
        wf = @workflow "$name-$(1 + 1)" begin
            when(true) -> begin
                push!(log, 1)
                push!(log, 2)
            end
        end
        @test wf.name == "computed-2"
        quietly(wf)
        @test log == [1, 2]
        quietly(@workflow "one line" when(true) -> push!(log, 3))
        @test log[end] == 3
        @test (@workflow :symbol begin end).name == "symbol"

        # A name the macro uses inside must not clash with the caller's.
        seen = [10]
        quietly(@workflow "clash" begin
            when(seen[1] == 10) -> push!(log, seen[1])
        end)
        @test log[end] == 10
    end

    @testset "names come from the source" begin
        f() = nothing
        wf = @workflow "names" begin
            when(time_is("02:00")) -> f()
            when(true) -> begin
                f()
                f()
            end
        end
        @test wf.rules[1].trigger.name == "time_is(\"02:00\")"
        @test wf.rules[1].action.name == "f()"
        @test wf.rules[2].action.name == "f(); f()"
    end

    @testset "refused: $code" for (code, message) in [
        "@workflow \"w\" begin\n backup()\nend" => "expected `when(condition) -> action`",
        "@workflow \"w\" begin\n if x\n y()\n end\nend" => "expected `when(condition) -> action`",
        "@workflow \"w\" begin\n x -> y()\nend" => "expected `when(condition) -> action`",
        "@workflow \"w\" begin\n when(x)\nend" => "expected `when(condition) -> action`",
        "@workflow \"w\" begin\n when() -> f()\nend" => "exactly one condition",
        "@workflow \"w\" begin\n when(a, b) -> f()\nend" => "exactly one condition",
        "@workflow \"w\" begin\n when(a = 1) -> f()\nend" => "exactly one condition",
        "@workflow \"w\" begin\n when(true) -> backup\nend" => "write `backup()`",
        "@workflow \"w\" begin\n when(true) -> begin end\nend" => "the action is empty"]
        @test occursin(message, something(expansion_error(code), ""))
    end

    @testset "an error names the line" begin
        code = "@workflow \"w\" begin\n when(true) -> f()\n oops()\nend"
        @test occursin(":3:", expansion_error(code))
    end

    @testset "errors are passed on" begin
        @test_throws ArgumentError quietly(@workflow "w" when(1) -> print())
        @test_throws ArgumentError quietly(@workflow "w" when(nothing) -> print())
        @test_throws ErrorException quietly(@workflow "w" when(true) -> error("failed"))
    end
end

@testset "time_is" begin
    day = DateTime(2026, 1, 1)
    held = [m for m in 0:1439 if _time_is("02:05", day + Minute(m))]
    @test held == [125]
    @test _time_is("2:05", day + Minute(125) + Second(59))
    @test !_time_is("02:05", day + Minute(126))
    @test _time_is("00:00", day) && _time_is("23:59", day - Millisecond(1))
    @test time_is(Dates.format(now(), "HH:MM")) || time_is(Dates.format(now(), "HH:MM"))
    for bad in ["24:00", "12:60", "noon", "", "02:00:00", "2", "02:00\n"]
        @test_throws ArgumentError time_is(bad)
    end
end

@testset "file_changed" begin
    mktempdir() do dir
        path = joinpath(dir, "data")
        first_, second_, both = 0, 0, 0
        allowed = false
        wf = @workflow "files" begin
            when(file_changed(path)) -> (first_ += 1)
            when(file_changed(path)) -> (second_ += 1)
            when(allowed && file_changed(path)) -> (both += 1)
        end
        check() = (quietly(wf); (first_, second_, both))

        @test check() == (0, 0, 0)          # records a missing file
        @test check() == (0, 0, 0)
        write(path, "a")
        @test check() == (1, 1, 0)          # created; both rules see it
        @test check() == (1, 1, 0)
        write(path, "ab")
        @test check() == (2, 2, 0)          # modified
        allowed = true
        @test check() == (2, 2, 0)          # the third rule sees it for the first time
        rm(path)
        @test check() == (3, 3, 1)          # deleted
        @test check() == (3, 3, 1)

        watched = Trigger("plain", file_changed(dir))
        @test !watched.check()
        write(joinpath(dir, "new"), "")
        @test watched.check()
        @test !watched.check()
    end
end
