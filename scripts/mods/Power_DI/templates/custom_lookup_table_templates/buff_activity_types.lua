-- Read the native definitions: the save-safe BuffTemplates lookup strips callbacks.
local BuffTemplates = require("scripts/settings/buff/buff_templates")
local ArchetypeTalents = require("scripts/settings/ability/archetype_talents/archetype_talents")

local passive, coherency = {}, {}
for _, talents in pairs(ArchetypeTalents) do
    for _, talent in pairs(talents) do
        local grant = talent.passive and talent.passive.buff_template_name
        local aura = talent.coherency and talent.coherency.buff_template_name
        if grant then passive[grant] = true end
        if aura then coherency[aura] = true end
    end
end

local function classify(name, template)
    local class = template.class_name
    if template.duration or template.active_duration or template.proc_events
        or class == "proc_buff" or class and class:match("_proc_buff$")
        or class == "proc_extendable_duration_buff" or class == "timed_trigger_buff"
        or class == "veteran_stealth_bonuses_buff" then
        return "timed_or_proc"
    end

    if coherency[name] or template.check_active_func or template.conditional_exit_func
        or template.conditional_stack_exit_func or template.conditional_stat_buffs_func
        or template.conditional_keywords_func or template.conditional_keywords_funcs
        or template.conditional_limit_range_stat_buffs_func or class == "conditional_switch_stat_buff" then
        return "conditional"
    end

    -- An untimed template is not necessarily always granted. Require a loadout passive with static effects.
    local curio = template.buff_category == "gadget"
    local static_class = class == "buff" or curio and (class == "stepped_range_buff" or class == "limit_range_buff")
    if static_class and (curio or passive[name])
        and (template.stat_buffs or template.lerped_stat_buffs or template.keywords)
        and not (template.start_func or template.update_func or template.pre_update_func or template.post_update_func
            or template.post_update_keywords_and_stats_func or template.child_buff_template or template.refresh_func) then
        return "passive"
    end
end

local activity_types = {}
for name, template in pairs(BuffTemplates) do
    activity_types[name] = classify(name, template)
end
return activity_types
