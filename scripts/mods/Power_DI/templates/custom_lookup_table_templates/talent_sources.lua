local ArchetypeTalents = require("scripts/settings/ability/archetype_talents/archetype_talents")
local sources = {}

for _, talents in pairs(ArchetypeTalents) do
    for name, talent in pairs(talents) do
        local display_name = talent.display_name
        if type(display_name) == "string" then
            local source = sources[name]
            if source == nil then
                sources[name] = {display_name = display_name, icon = talent.icon}
            elseif source and source.display_name ~= display_name then
                -- The network names a talent, not the class whose label to use.
                sources[name] = false
            elseif source and source.icon ~= talent.icon then
                source.icon = nil
            end
        end
    end
end

return sources
