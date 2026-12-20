local mod = get_mod("Power_DI")
local PDI
local dataset_manager = {}

dataset_manager.registered_datasets = {}
local function_set, run_builtin, must_yield, is_array
local publications = setmetatable({}, {__mode = "k"})
local builtin_datasets = {}
local BUILTIN_CACHE_FORMAT, CUSTOM_CACHE_FORMAT = "pdi-audit-1:", "pdi-audit-2:"

--Wrap a function with a the coroutine yield check--
local function coroutine_wrapper(self,fn)
    local coroutine_function = function(...)
        if must_yield(self) then
            coroutine:yield()
        end
        return fn(...)
    end
    return coroutine_function
end
--Coroutine to clone a datasource to a dataset--
local function clone_datasource_coroutine (self, datasource_name)
    PDI.debug("clone_datasource_coroutine","start")
    if self.datasource_proxies[datasource_name] then
        self.dataset = PDI.utilities.safe_clone(self.datasources[datasource_name], true)
        PDI.debug("clone_datasource_coroutine","end")
    end
end

-- Transform a captured append prefix without cloning raw rows first.
local function project_append_coroutine(self, datasource, prefix, project)
    local output, clone = self.dataset, PDI.utilities.safe_clone
    if is_array(datasource) then
        for i = 1, prefix do
            if must_yield(self) then coroutine.yield() end
            output[i] = project(datasource[i], clone)
        end
    else
        for key, row in pairs(datasource) do
            if must_yield(self) then coroutine.yield() end
            output[key] = project(row, clone)
        end
    end
end

--Coroutine to append a dataset with an other datasource--
local function append_datasource_coroutine (self, datasource_name)
    PDI.debug("append_datasource_coroutine", "start")
    if self.datasource_proxies[datasource_name] then
        local input_table = self.dataset
        local datasource = self.datasources[datasource_name]
        if is_array(input_table) and is_array(datasource) then
            PDI.debug("append_datasource_coroutine", "array")
            local original_size = #input_table
            for k, v in ipairs(input_table) do
                if must_yield(self) then
                    coroutine.yield()
                end
                input_table[k].original_index = k
            end
            for k, v in ipairs(datasource) do
                if must_yield(self) then
                    coroutine.yield()
                end
                input_table[original_size+k] = PDI.utilities.safe_clone(v)
                input_table[original_size+k].original_index = k
            end
            PDI.debug("append_datasource_coroutine", "end")
        elseif type(input_table) == "table" then
            PDI.debug("append_datasource_coroutine", "table")
            for k, v in pairs(datasource) do
                if must_yield(self) then
                    coroutine.yield()
                end
                if rawget(input_table, k) ~= nil then
                    error(("Dataset %q cannot append datasource %q: duplicate key %q. Use unique keys or merge the rows explicitly.")
                        :format(self.name, datasource_name, tostring(k)), 0)
                end
                input_table[k] = PDI.utilities.safe_clone(v)
            end
            PDI.debug("append_datasource_coroutine", "end")
        end
    end
end

--Coroutine to iterate over a dataset--
local function iterate_dataset_coroutine(self, calculation_function)
    PDI.debug("iterate_dataset_coroutine", "start")
    local calculation_function = coroutine_wrapper(self,calculation_function)
    if is_array(self.dataset) then
        PDI.debug("iterate_dataset_coroutine", "array")
        for k, v in ipairs(self.dataset) do
            calculation_function(k,v)
        end
    else
        PDI.debug("iterate_dataset_coroutine", "table")
        for k, v in pairs(self.dataset) do
            calculation_function(k,v)
        end
    end
    PDI.debug("iterate_dataset_coroutine", "end")
end

--Coroutine to iterate over a datasource--
local function iterate_datasource_coroutine(self, datasource, calculation_function)
    PDI.debug("iterate_datasource_coroutine", "start")
    local calculation_function = coroutine_wrapper(self,calculation_function)
    if is_array(datasource) then
        PDI.debug("iterate_datasource_coroutine", "array")
        for k, v in ipairs(datasource) do
            if type(v) == "table" then
                v = PDI.utilities.safe_clone(v)
            end
            calculation_function(k,v)
        end
    else
        PDI.debug("iterate_datasource_coroutine", "table")
        for k, v in pairs(datasource) do
            if type(v) == "table" then
                v = PDI.utilities.safe_clone(v)
            end
            calculation_function(k,v)
        end
    end
    PDI.debug("iterate_datasource_coroutine", "end")
end

--Coroutine to sort a dataset--
local function sort_dataset_coroutine (self, sort_function)
    local function set2( t , i , j , ival , jval )
        t[ i ] = ival ; -- lua_rawseti(L, 1, i);
        t[ j ] = jval ; -- lua_rawseti(L, 1, j);
     end
     local function default_comp( a , b )
        return a < b
     end
    local function auxsort( t , l , u , sort_comp )
 
        while l < u do 
            if PDI.coroutine_manager.must_yield(self) then
                coroutine:yield()
            end
           -- sort elements a[l], a[(l+u)/2] and a[u]
     
           do
              local a = t[ l ] -- lua_rawgeti(L, 1, l);
              local b = t[ u ] -- lua_rawgeti(L, 1, u);
     
              if sort_comp( b , a ) then
                 set2( t , l , u , b , a ) -- /* swap a[l] - a[u] */
              end
           end
     
           if u - l == 1 then break end -- only 2 elements
     
           local i = math.floor( ( l + u ) / 2 ) ; -- -- for tail recursion (i).
     
           do
              local a = t[ i ] -- lua_rawgeti(L, 1, i);
              local b = t[ l ] -- lua_rawgeti(L, 1, l);
     
              if sort_comp( a , b ) then -- a[i] < a[l] ?
                 set2( t , i , l , b , a )
              else
                 b = nil -- remove a[l]
                 b = t[ u ]
                 if sort_comp( b , a ) then -- a[u]<a[i] ?
                    set2( t , i , u , b , a )
                 end
              end
           end
     
           if u - l == 2 then break end ; -- only 3 elements
     
           local P = t[ i ] -- Pivot.
           local P2 = P -- lua_pushvalue(L, -1);
           local b = t[ u - 1 ]
     
           set2( t , i , u - 1 , b , P2 )
           -- a[l] <= P == a[u-1] <= a[u], only need to sort from l+1 to u-2 */
     
           i = l ;
     
           local j = u - 1 ; -- for tail recursion (j).
     
           while true do -- for( ; ; )
              -- invariant: a[l..i] <= P <= a[j..u]
              -- repeat ++i until a[i] >= P
     
              i = i + 1 ; -- ++i
              local a = t[ i ] -- lua_rawgeti(L, 1, i)
     
              while sort_comp( a , P ) do
                 i = i + 1 ; -- ++i
                 a = t[ i ] -- lua_rawgeti(L, 1, i)
              end
     
              -- repeat --j until a[j] <= P
     
              j = j - 1 ; -- --j
              local b = t[ j ]
     
              while sort_comp( P , b ) do
                 j = j - 1 ; -- --j
                 b = t[ j ] -- lua_rawgeti(L, 1, j)
              end
     
              if j < i then
                 break
              end
     
              set2( t , i , j , b , a )
           end -- End for.
     
           t[ u - 1 ] , t[ i ] = t[ i ] , t[ u - 1 ] ;
     
           -- a[l..i-1] <= a[i] == P <= a[i+1..u] */
           -- adjust so that smaller half is in [j..i] and larger one in [l..u] */
     
           if ( i - l ) < ( u - i ) then
              j = l ;
              i = i - 1 ;
              l = i + 2 ;
           else
              j = i + 1 ;
              i = u ;
              u = j - 2 ;
           end
     
           auxsort( t , j , i , sort_comp ) ;  -- call recursively the smaller one */
     
        end
        -- end of while
        -- repeat the routine for the larger one
     
     end
    PDI.debug("sort_dataset_coroutine", "start")
    assert(type(self.dataset) == "table")
    if sort_function then
       assert(type(sort_function) == "function")
    end
 
    auxsort(self.dataset, 1, #self.dataset, sort_function or default_comp)
    PDI.debug("sort_dataset_coroutine", "end")
end

local function generate_lookup_proxies()
    local proxies = {}
    for name, data in pairs(PDI.lookup_manager.get_lookup_tables()) do
        proxies[name] = PDI.utilities.create_proxy_table(data)
    end
    return proxies
end

local function publication_state(session)
    local state = publications[session]
    if not state then
        state = {datasets = {}, reports = {}}
        publications[session] = state
    end
    return state
end

dataset_manager.publication_state = publication_state

dataset_manager.invalidate_session = function(session)
    publications[session] = nil
    session.datasets = {}
    session.reports = {}
    session.dataset_template_hash_lookup = {}
    session.report_template_hash_lookup = {}
    session.dataset_revision_lookup = {}
end

local function new_request(session, template, force, promise, token)
    local data = {
        name = template.name, template = template, session = session,
        session_id = session.info and session.info.session_id, force = force,
        datasources = {}, datasource_proxies = {}, lookup_proxies = generate_lookup_proxies(),
        dataset = {}, promise = promise, token = token,
    }
    for _, name in pairs(template.required_datasources) do
        local source = session.datasources[name]
        data.datasources[name] = source
        data.datasource_proxies[name] = PDI.utilities.create_proxy_table(source)
    end
    for name, fn in pairs(function_set) do
        data[name] = fn
    end
    if builtin_datasets[template.name] then data.run_builtin = run_builtin end
    return data
end

--Initialize module--
dataset_manager.init = function (input_table)
    PDI = input_table
    must_yield = PDI.coroutine_manager.must_yield
    is_array = PDI.utilities.is_array
    local dataset_templates = mod:io_dofile([[Power_DI\scripts\mods\Power_DI\templates\dataset_templates]])
    for dataset_name, dataset_template in pairs(dataset_templates) do
        mod.datasets.register_dataset(dataset_template)
        builtin_datasets[dataset_template.name] = true
    end
end

--Update function, currently not needed--
dataset_manager.update = function()

end

--Function to register a dataset, accessible via the API--
dataset_manager.register_dataset = function(dataset_template)
    local dataset_name = dataset_template.name
    if not dataset_name or type(dataset_name) ~= "string" then
        error("data source name must be a string")
    elseif not dataset_template or type(dataset_template) ~= "table" then
        error("required dataset template not supplied")
    elseif dataset_manager.registered_datasets[dataset_name] then
        error("dataset with the name \""..dataset_name.."\" already exists")
    else
        for _,v in pairs(dataset_template.required_datasources) do
            if not PDI.datasource_manager.registered_datasources[v] then
                error("data source with the name \""..v.."\" not found")
            end
        end

        local dataset_function = dataset_template.dataset_function
        dataset_template.dataset_function = string.dump(dataset_function)
        dataset_template.hash = PDI.utilities.hash(dataset_template)
        dataset_template.dataset_function = dataset_function
        dataset_manager.registered_datasets[dataset_name] = dataset_template
        return true
    end
end

--Function to get a list of the available datasets, accessible via the API--
dataset_manager.get_available_datasets = function()
    local output = {}
    local registered_datasets = dataset_manager.registered_datasets
    for dataset_name, _ in pairs(registered_datasets) do
        output[#output+1] = dataset_name
    end
    table.sort(output)
    return output
end

--Function to prepare the session data table for datasets--
dataset_manager.prepare_session = function(session)
    session.dataset_template_hash_lookup = session.dataset_template_hash_lookup or {}
    session.dataset_revision_lookup = session.dataset_revision_lookup or {}
    session.datasets = session.datasets or {}
end

--Returns a dataset template by name--
dataset_manager.get_dataset_template = function(dataset_name)
    return PDI.utilities.safe_clone(dataset_manager.registered_datasets[dataset_name])
end

local function dataset_cache_key(template)
    -- Built-in templates only append to empty datasets; old custom caches may hide collisions.
    local key = (builtin_datasets[template.name] and BUILTIN_CACHE_FORMAT or CUSTOM_CACHE_FORMAT) .. template.hash
    if template.uses_minion_categories then
        key = key .. ":" .. PDI.lookup_manager.get_minion_categories_revision()
    end
    if template.uses_damage_categories then
        key = key .. ":" .. PDI.lookup_manager.get_damage_categories_revision()
    end
    if template.uses_game_build then
        key = key .. ":" .. APPLICATION_SETTINGS.game_version
    end
    if template.uses_master_items then
        key = key .. ":" .. PDI.lookup_manager.get_master_items_revision()
    end
    return key
end

local function matches_dataset_cache(session, name, key)
    return session.dataset_template_hash_lookup[name] == key
        and session.dataset_revision_lookup[name] ~= nil
        and session.datasets[name] ~= nil
end

dataset_manager.check_dataset_template_hash = function(session, template)
    return matches_dataset_cache(session, template.name, dataset_cache_key(template))
end

local function reject_request(data, err)
    if not data.settled then
        data.settled = true
        data.promise:reject(err)
    end
end

local function publish_request(data)
    if data.settled or not data.template_done or not data.completion_requested then return end
    if data.request_current and not data.request_current() then
        reject_request(data, PDI.coroutine_manager.cancelled)
        return
    end
    local session, name = data.session, data.name
    local state = publications[session]
    if state and state.datasets[name] == data.token then
        local revision = (session.dataset_revision_lookup[name] or 0) + 1
        session.datasets[name] = data.dataset
        session.dataset_revision_lookup[name] = revision
        session.dataset_template_hash_lookup[name] = data.cache_key
    end
    data.settled = true
    data.promise:resolve({data.dataset, false})
end

local function finish_request(data)
    local ok, err = pcall(publish_request, data)
    if not ok then reject_request(data, err) end
end

-- Templates must return their asynchronous chain or handle its errors themselves.
-- Explicit complete_dataset remains the success signal, including for nil-returning templates.
dataset_manager.generate_dataset = function(session, template, force, timing, request_current)
    local name = template.name
    local state = publication_state(session)
    local token = {}
    state.datasets[name] = token
    local cache_key = not force and dataset_cache_key(template) or nil
    if cache_key and matches_dataset_cache(session, name, cache_key) then
        return PDI.promise.resolved({session.datasets[name], true})
    end
    local promise = PDI.promise:new()
    local data = new_request(session, template, force, promise, token)
    data.cache_key = cache_key
    data.timing = timing
    data.request_current = request_current
    PDI.promise.resolved():next(function()
        if request_current and not request_current() then
            return PDI.promise.rejected(PDI.coroutine_manager.cancelled)
        end
        return template.dataset_function(data)
    end):next(function()
        data.template_done = true
        finish_request(data)
    end, function(err)
        reject_request(data, err)
    end)
    return promise
end

--Dataset creation helper functions, these functions are available to the dataset creation functions--

--Function that need to be called by the dataset creation function to resolve the promise--
dataset_manager.dataset_complete = function(self)
    if self.completion_requested then return end
    self.completion_requested = true
    finish_request(self)
end

local function schedule(self, fn, ...)
    local promise = PDI.coroutine_manager.new(fn, self.timing, self.request_current, self, ...)
    promise:catch(function(err) reject_request(self, err) end)
    return promise
end

run_builtin = function(self, fn)
    return schedule(self, fn, must_yield)
end

--Function to append the dataset with a datasource, returns a promise, uses coroutines--
dataset_manager.append_dataset = function(self, datasource_name)
    if next(self.dataset) == nil then
        return schedule(self, clone_datasource_coroutine, datasource_name)
    else
        return schedule(self, append_datasource_coroutine, datasource_name)
    end
end

--Function to iterate over the dataset, returns a promise, uses coroutines--
dataset_manager.iterate_dataset = function(self, calculation_function)
    return schedule(self, iterate_dataset_coroutine, calculation_function)
end

--Function to iterate over a datasource, returns a promise, uses coroutines--
dataset_manager.iterate_datasource = function(self, data_source_name, calculation_function)
    local required_datasources = self.template.required_datasources
    local has_datasource_required = false
    for _, required_datasource_name in ipairs(required_datasources) do
        if required_datasource_name == data_source_name then
            has_datasource_required = true
        end
    end

    if not has_datasource_required then
        error("Use of datasource has not been declared")
        return
    end
    
    local datasource = self.datasources[data_source_name]
    return schedule(self, iterate_datasource_coroutine, datasource, calculation_function)
end

--Function to sort the dataset, returns a promise, uses coroutines--
dataset_manager.sort_dataset = function(self, sort_function)
    return schedule(self, sort_dataset_coroutine, sort_function)
end

--Array with the functions that will be made available to the dataset creation functions--
function_set = {
    append_dataset = dataset_manager.append_dataset,
    project_append = function(self, datasource_name, prefix, project)
        return schedule(self, project_append_coroutine, self.datasources[datasource_name], prefix, project)
    end,
    iterate_dataset = dataset_manager.iterate_dataset,
    iterate_datasource = dataset_manager.iterate_datasource,
    sort_dataset = dataset_manager.sort_dataset,
    complete_dataset = dataset_manager.dataset_complete,
}
return dataset_manager 
