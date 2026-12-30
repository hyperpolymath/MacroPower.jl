# SPDX-License-Identifier: MPL-2.0
"""
    MacroPower

Trigger and action automation. Define a workflow with the `@workflow` macro, or
from `Trigger`s and `Action`s, then check it with `run_workflow`.

# Example
```julia
using MacroPower

flow = @workflow "Reports" begin
    when(time_is("02:00")) -> println("Good night")
    when(file_changed("data.csv")) -> println("New data")
end
run_workflow(flow)
```
"""
module MacroPower

using Dates

export Workflow, Trigger, Action, Rule, @workflow, run_workflow
export time_is, file_changed

"""
    Trigger(name, check)

A named condition. `check` takes no arguments and returns `true` or `false`.
"""
struct Trigger
    name::String
    check::Function # Returns Bool
end

"""
    Action(name, execute)

A named thing to do. `execute` takes no arguments; its result is ignored.
"""
struct Action
    name::String
    execute::Function # Returns anything
end

"""
    Rule(trigger, action)

One action that belongs to one trigger. `@workflow` makes a rule from each
`when` line.
"""
struct Rule
    trigger::Trigger
    action::Action
end

"""
    Workflow(name, triggers, actions)
    Workflow(name, rules)

A named set of things to check. With `triggers` and `actions`, every trigger that
holds runs all the actions. With `rules`, each trigger runs only its own action.
"""
struct Workflow
    name::String
    triggers::Vector{Trigger}
    actions::Vector{Action}
    rules::Vector{Rule}
end
Workflow(name, triggers, actions) = Workflow(name, triggers, actions, Rule[])
Workflow(name, rules::Vector{Rule}) = Workflow(name, Trigger[], Action[], rules)

# ---------------------------------------------------------------------------
# Conditions
# ---------------------------------------------------------------------------

"""
    time_is("HH:MM") -> Bool

Whether the local time is in the given minute. It stays `true` for that whole
minute, so check a workflow once a minute to run its action once.
"""
time_is(time::AbstractString) = _time_is(time, now())

function _time_is(time::AbstractString, moment::DateTime)
    occursin(r"\A([01]?[0-9]|2[0-3]):[0-5][0-9]\z", time) ||
        throw(ArgumentError("time_is needs a time such as \"02:00\", not \"$time\""))
    return parse.(Int, split(time, ':')) == [hour(moment), minute(moment)]
end

struct FileChanged
    path::String
end

"""
    file_changed(path)

A condition for `when`: whether the file at `path` was created, deleted or modified
since the same rule last checked it. The first check only records the file, so it
does not hold. For a directory, this covers entries added or removed directly in
it, not changes inside its files.

An action that modifies the file it watches makes the condition hold again at the
next check.

To use it without `@workflow`, write `Trigger(name, file_changed(path))`.
"""
file_changed(path::AbstractString) = FileChanged(abspath(path))

function Trigger(name::AbstractString, condition::FileChanged)
    seen = Dict{String,Any}()
    return Trigger(name, () -> _holds(seen, condition))
end

"""
Evaluate one part of a `when` condition. `seen` belongs to one rule, so that two
rules can watch the same file without hiding its changes from each other.
"""
_holds(seen, value::Bool) = value
_holds(seen, value) =
    throw(ArgumentError("a `when` condition must be true or false, not $(repr(value))"))
function _holds(seen, condition::FileChanged)
    info = stat(condition.path)
    state = ispath(info) ? (info.mtime, info.size, info.inode) : nothing
    changed = haskey(seen, condition.path) && seen[condition.path] != state
    seen[condition.path] = state
    return changed
end

# ---------------------------------------------------------------------------
# The macro
# ---------------------------------------------------------------------------

"""
    @workflow name begin
        when(condition) -> action
        ...
    end

Define a [`Workflow`](@ref) with one rule for each `when` line. Nothing in the
block runs until `run_workflow` checks the workflow.

- `condition` is any expression that gives `true` or `false`. It is evaluated at
  every check. It can use [`time_is`](@ref) and [`file_changed`](@ref), and combine
  parts with `&&`, `||` and `!`. As usual, a part that is not needed is not
  evaluated, so a `file_changed` there does not see the file at that check.
- `action` is any expression, or a `begin ... end` block.

Anything else in the block is an error when the workflow is defined.
"""
macro workflow(name, block)
    lines = block isa Expr && block.head === :block ? block.args : Any[block]
    rules = Expr[]
    where_ = __source__
    for line in lines
        if line isa LineNumberNode
            where_ = line
        else
            push!(rules, _rule(line, where_))
        end
    end
    return :(Workflow(string($(esc(name))), Rule[$(rules...)]))
end

"""Build the code that makes one `Rule` from one line of a `@workflow` block."""
function _rule(line, where_::LineNumberNode)
    fail(message) = throw(ArgumentError("@workflow at $(where_.file):$(where_.line): $message"))
    Meta.isexpr(line, :->, 2) && Meta.isexpr(line.args[1], :call) && line.args[1].args[1] === :when ||
        fail("expected `when(condition) -> action`, not `$(_text(line))`")
    length(line.args[1].args) == 2 && !Meta.isexpr(line.args[1].args[2], (:parameters, :kw, :...)) ||
        fail("`when` takes exactly one condition")
    condition, action = line.args[1].args[2], line.args[2]

    steps = _steps(action)
    isempty(steps) && fail("the action is empty")
    if length(steps) == 1 && only(steps) isa Symbol
        fail("the action `$(only(steps))` does nothing; to call it, write `$(only(steps))()`")
    end
    return quote
        let seen = Dict{String,Any}()
            Rule(Trigger($(_text(condition)), () -> $(_condition(condition))),
                 Action($(_text(action)), () -> $(esc(action))))
        end
    end
end

"""Wrap each part of a condition in `_holds`, keeping `&&`, `||` and `!` around them."""
function _condition(ex)
    if Meta.isexpr(ex, (:&&, :||))
        return Expr(ex.head, map(_condition, ex.args)...)
    elseif Meta.isexpr(ex, :call, 2) && ex.args[1] === :!
        return :(!$(_condition(ex.args[2])))
    end
    return :(_holds(seen, $(esc(ex))))
end

_steps(ex) = Meta.isexpr(ex, :block) ? filter(x -> !(x isa LineNumberNode), ex.args) : Any[ex]

"""A short one-line text for an expression, used as the name of a trigger or action."""
function _text(ex)
    steps = (string(x isa Expr ? Base.remove_linenums!(copy(x)) : x isa String ? repr(x) : x)
             for x in _steps(ex))
    text = replace(join(steps, "; "), r"\s+" => " ")
    return length(text) > 60 ? first(text, 57) * "..." : text
end

# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------

"""
    run_workflow(wf)

Check every trigger once, in order, and run the actions of those that hold. This
does not wait or repeat; call it in a loop to keep checking. An error in a
condition or an action stops the check and is passed on.
"""
function run_workflow(wf::Workflow)
    println("Running workflow: $(wf.name)...")
    for trigger in wf.triggers
        _fire(trigger, wf.actions)
    end
    for rule in wf.rules
        _fire(rule.trigger, (rule.action,))
    end
    return nothing
end

function _fire(trigger::Trigger, actions)
    trigger.check() || return
    println("  Triggered by: $(trigger.name)")
    for action in actions
        println("  Executing: $(action.name)")
        action.execute()
    end
end

end # module
