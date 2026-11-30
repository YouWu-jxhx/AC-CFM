function result_cascade = accfm_observed(network, initial_contingency, settings)
% the AC Cascading Fault Model
%   accfm(network, initial_contingency, settings) runs the AC-CFM in
%   network with initial_contingency and settings
%   result_cascade = accfm( ___ ) returns the cascade result structure

%   AC-CFM
%   Copyright (c) 2020, Matthias Noebels
%   This file is part of AC-CFM.
%   Covered by the 3-clause BSD License (see LICENSE file for details).

    % define matpower constants
    define_constants;
    
    % load empty initial contingency if no other specified
    if ~exist('initial_contingency', 'var') || ~isstruct(initial_contingency)
        initial_contingency = struct;
    end
    
    if ~isfield(initial_contingency, 'buses')
        initial_contingency.buses = [];
    end
    
    if ~isfield(initial_contingency, 'branches')
        initial_contingency.branches = [];
    end
    
    if ~isfield(initial_contingency, 'gens')
        initial_contingency.gens = [];
    end
    
    startTime = tic;
    
    % ensure there are no components in the contingency that don't exist
    initial_contingency.buses(initial_contingency.buses > size(network.bus, 1)) = [];
    initial_contingency.branches(initial_contingency.branches < 1 | initial_contingency.branches > size(network.branch, 1)) = [];
    initial_contingency.gens(initial_contingency.gens > size(network.gen, 1)) = [];
    
    % load default settings if no other specified
    if ~exist('settings', 'var') || ~isstruct(settings)
        settings = get_default_settings();
    end

    % add custom fields for identification of elements after extracting
    % islands
    network.bus_id = (1:size(network.bus, 1)).';
    network.gen_id = (1:size(network.gen, 1)).';
    network.branch_id = (1:size(network.branch, 1)).';
    
    % add custom fields for result variables
    network.branch_tripped = zeros(size(network.branch, 1), settings.max_recursion_depth);
    network.bus_tripped = zeros(size(network.bus, 1), settings.max_recursion_depth);
    network.bus_uvls = zeros(size(network.bus, 1), settings.max_recursion_depth);
    network.bus_ufls = zeros(size(network.bus, 1), settings.max_recursion_depth);
    network.gen_tripped = zeros(size(network.gen, 1), settings.max_recursion_depth);
    network.load = zeros(settings.max_recursion_depth, 1);
    network.uvls_steps = zeros(size(network.bus, 1), 1);
    network.generation_before = sum(network.gen(:, PG));
    network.pf_count = 0;
    
    % add custom fields to include in MATPOWER case structs
    settings.custom.bus{1} = {'bus_id', 'bus_tripped', 'bus_uvls', 'bus_ufls', 'uvls_steps'};
    settings.custom.gen{1} = {'gen_id', 'gen_tripped'};
    settings.custom.branch{1} = {'branch_id', 'branch_tripped'};
    
    % get load before cascade
    load_initial = sum(network.bus(:, PD));
    
    % initialise cascade graph
    network.G = digraph();
    network.G = addnode(network.G, table({'root'}, size(network.bus, 1), {'root'}, load_initial, length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
    observe_node(settings, network, 0, 0, 'root', 'root');
    
    % apply initial contingency
    network.bus(initial_contingency.buses, BUS_TYPE) = NONE;
    network.branch(initial_contingency.branches, BR_STATUS) = 0;
    network.gen(initial_contingency.gens, GEN_STATUS) = 0;
    
    network.G = addnode(network.G, table({'event'}, size(network.bus, 1), {'event'}, load_initial, length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
    observe_node(settings, network, 0, 0, 'event', 'event');
    network.G = addedge(network.G, table({'root' 'event'}, {'EV'}, 1, 1, NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
    
    observe(settings, 'after_initial', network, 0, 0, 'event', initial_contingency);
    % disable MATLAB warnings
    warning('off', 'MATLAB:nearlySingularMatrix');
    warning('off', 'MATLAB:singularMatrix');
    
    % start the recursion
    result_cascade = apply_recursion(network, settings);
    
    % enable MATLAB warnings
    warning('on', 'MATLAB:nearlySingularMatrix');
    warning('on', 'MATLAB:singularMatrix');
    
    % get load after cascade
    load_final = sum(result_cascade.bus(:, PD));
    
    % calculate ls
    if research_rules(settings) && load_initial == 0
        result_cascade.ls_total = 0;
        result_cascade.ls_ufls = 0;
        result_cascade.ls_uvls = 0;
        result_cascade.ls_vcls = 0;
        result_cascade.ls_opf = 0;
        result_cascade.ls_tripped = 0;
    else
        result_cascade.ls_total =  (1 - load_final / load_initial);
        result_cascade.ls_ufls = sum(result_cascade.G.Edges.LS(strcmp(result_cascade.G.Edges.Type, 'UFLS'))) / load_initial;
        result_cascade.ls_uvls = sum(result_cascade.G.Edges.LS(strcmp(result_cascade.G.Edges.Type, 'UVLS'))) / load_initial;
        result_cascade.ls_vcls = sum(result_cascade.G.Edges.LS(strcmp(result_cascade.G.Edges.Type, 'VC'))) / load_initial;
        result_cascade.ls_opf = sum(result_cascade.G.Edges.LS(strcmp(result_cascade.G.Edges.Type, 'OPF'))) / load_initial;
        result_cascade.ls_tripped = result_cascade.ls_total - result_cascade.ls_ufls - result_cascade.ls_uvls - result_cascade.ls_vcls - result_cascade.ls_opf;
    end

    result_cascade.elapsed = toc(startTime);
    
    % in verbose mode, display graph
    if settings.verbose
        fprintf('Cascade halted. Elapsed time: %.2fs\n', result_cascade.elapsed);
        fprintf('Total load shedding: %.2f%%\n', 100 * result_cascade.ls_total);
        fprintf('Load shedding UFLS: %.2f%% \n', 100 * result_cascade.ls_ufls);
        fprintf('Load shedding UVLS: %.2f%% \n', 100 * result_cascade.ls_uvls);
        fprintf('Load shedding VCLS: %.2f%% \n', 100 * result_cascade.ls_vcls);
        fprintf('Load shedding non-converging OPF: %.2f%% \n', 100 * result_cascade.ls_opf);
        fprintf('Load shedding tripped: %.2f%% \n', 100 * result_cascade.ls_tripped);
        
        plot_cascade_graph(result_cascade);
    end
    
end

function network = apply_recursion(network, settings, i, k, Gnode_parent)

    % define MATPOWER constants
    define_constants;

    % default values
    if ~exist('i', 'var')
        i = 1;
    end
    
    if ~exist('k', 'var')
        k = 0;
    end
    
    if ~exist('Gnode_parent', 'var')
        Gnode_parent = 'event';
    end
    
    observe(settings, 'island_enter', network, i, k, Gnode_parent, struct());
    % error if iteration limit reached
    if i > settings.max_recursion_depth || (~research_rules(settings) && i+k > settings.max_recursion_depth)
        error('Iteration limit reached');
    end
    
    % find all islands
    [groups, isolated] = find_islands(network);
    isolated = num2cell(isolated);

    % combine islands and isolated buses
    if size(groups) == 0
        %islands = {isolated{:}};
        islands = isolated(:);
    else
        islands = [groups(:)', isolated(:)'];
        %islands = {groups{:}, isolated{:}};
    end
    
    % if there is more than one island, iterate through all of them
    % SIBLING CASE
    if length(islands) > 1

        if settings.verbose
            fprintf(repmat(' ', 1, i))
            fprintf('%d islands and %d isolated nodes detected\n', length(groups), length(isolated));
        end

        for j = 1:length(islands)
            
            if settings.verbose
                fprintf(repmat(' ', 1, i))
                fprintf('Island: [');
                fprintf(repmat(' %d', 1, size(islands{j}, 1)), network.bus(islands{j}, BUS_I));
                fprintf(' ]\n');
            end
            
            % extract the current island
            island = extract_islands(network, islands, j, settings.custom);
            
            % reset bus types to PV for all generating buses
            island.bus(island.bus(:, BUS_TYPE) == PQ & ismember(island.bus(:, BUS_I), island.gen(:, GEN_BUS)), BUS_TYPE) = PV;
            
            % initialise result variables
            island.load = zeros(settings.max_recursion_depth, 1);
            island.generation_before = sum(island.gen(:, PG));
            island.pf_count = 0;
            
            Gnode_name = get_hash();
            network.G = addnode(network.G, table({Gnode_name}, size(island.bus, 1), {''}, sum(island.bus(:, PD)), length(find(island.gen(:, GEN_STATUS) == 1)), length(find(island.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
            observe_node(settings, island, i, k, Gnode_name, '');
            network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'ISL'}, 1, 1, NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
            island.G = network.G;
            
            observe(settings, 'island_split', island, i, k, Gnode_name, struct('source', Gnode_parent));
            % apply recursion to every island
            island = apply_recursion(island, settings, i, 0, Gnode_name);
            
            % store result variables
            network.bus(ismember(network.bus_id, island.bus_id), :) = island.bus;
            network.bus_tripped(ismember(network.bus_id, island.bus_id), :) = island.bus_tripped;
            network.bus_uvls(ismember(network.bus_id, island.bus_id), :) = island.bus_uvls;
            network.bus_ufls(ismember(network.bus_id, island.bus_id), :) = island.bus_ufls;
            network.uvls_steps(ismember(network.bus_id, island.bus_id)) = island.uvls_steps;
            network.gen(ismember(network.gen_id, island.gen_id), :) = island.gen;
            network.gen_tripped(ismember(network.gen_id, island.gen_id), :) = island.gen_tripped;
            network.branch(ismember(network.branch_id, island.branch_id), :) = island.branch;
            network.branch_tripped(ismember(network.branch_id, island.branch_id), :) = island.branch_tripped;
            
            network.load(i:end) = network.load(i:end) + island.load(i:end);
            
            network.pf_count = network.pf_count + island.pf_count;
            
            network.G = island.G;
        end
        
    % if only one island, apply protection mechanmisms
    elseif length(islands) == 1
        
        Gnode_name = '';
        
        %network_before = network;
            
        % deactivate all buses if there is
        % - no active generation available
        % - no grid-forming generation available and this is required
        % - no loads connected
        if (sum(network.gen(network.gen(:, PMAX) > 0 & network.gen(:, GEN_STATUS) == 1, PMAX)) == 0) || (~isempty(settings.grid_forming) && isfield(network, 'gentype') && ~any(ismember(network.gentype(network.gen(:, GEN_STATUS) == 1), settings.grid_forming))) || ~has_demand(network, settings, PD, QD)

            network.G.Edges.LS(outedges(network.G, Gnode_parent)) = sum(network.bus(:, PD));
            network.G.Nodes.Type(findnode(network.G, Gnode_parent)) = {'failure'};
            network.G.Nodes.Load(findnode(network.G, Gnode_parent)) = 0;
            network.G.Nodes.Generators(findnode(network.G, Gnode_parent)) = 0;
            network.G.Nodes.Lines(findnode(network.G, Gnode_parent)) = 0;
            
            observe(settings, 'island_without_supply', network, i, k, Gnode_parent, struct('load_mw', sum(network.bus(:, PD)), 'no_demand', ~has_demand(network, settings, PD, QD), 'no_active_capacity', ~any(network.gen(:, PMAX) > 0 & network.gen(:, GEN_STATUS) == 1), 'no_grid_forming', ~isempty(settings.grid_forming) && isfield(network, 'gentype') && ~any(ismember(network.gentype(network.gen(:, GEN_STATUS) == 1), settings.grid_forming))));
            network = trip_nodes(network, network.bus(:, BUS_I));
            network.bus_tripped(:, i) = 1;
            observe(settings, 'island_deenergized', network, i, k, Gnode_parent, struct());

            if settings.verbose
                fprintf(repmat(' ', 1, i - k))
                
                if (~isempty(settings.grid_forming) && isfield(network, 'gentype') && ~any(ismember(network.gentype(network.gen(:, GEN_STATUS) == 1), settings.grid_forming)))
                    fprintf(' No grid-forming generation available.');
                elseif sum(network.gen(network.gen(:, PMAX) > 0 & network.gen(:, GEN_STATUS) == 1, PMAX)) == 0
                    fprintf(' No generation available.');
                end
                
                if sum(network.bus(:, PD)) == 0
                    fprintf(' No load connected.');
                end
                    
                fprintf('\n\n');
            end
        end
            
        % only proceed if there are active buses
        if size(network.bus(network.bus(:, BUS_TYPE) ~= NONE), 1) > 0
            
            % reset variables
            conditions_changed = 0;
            exceeded_lines = [];
            exceeded_buses = [];
            exceeded_gens_p = [];
            exceeded_gens_q = [];

            % make sure there is a reference bus
            network = add_reference_bus(network);
            
            % number of reference generators
            number_of_slack_gens = length(get_slack_gen(network));
            
            % model cannot deal with multiple reference buses
            if number_of_slack_gens > 1
                error("Multiple reference buses in one island");
                        
            % if no PQ buses (and thus no reference bus) are available, e.g. due to OXL/UXL, apply VCLS
            elseif number_of_slack_gens == 0
                observe(settings, 'missing_reference', network, i, k, Gnode_parent, struct());
                [network, Gnode_parent] = apply_vcls(network, settings, Gnode_parent, i, k);
                conditions_changed = 1;
            end
            
            if ~conditions_changed
                try
                    % keep previous power flow
                    network_prev = network;
                    
                    % run PF
                    network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
                    network.pf_count = network.pf_count + 1;

                    % distribute slack bus over all generators
                    network = distribute_slack(network, network_prev, settings, i, k, Gnode_parent);
                catch err
                    observe(settings, 'pf_exception', network, i, k, Gnode_parent, struct('identifier', err.identifier, 'message', err.message));
                    % sometimes it gives an error instead of non converging
                    % in this case set success = 0 and continue
                    network.success = 0;
                end

                % PF did not converge
                if ~network.success
                    observe(settings, 'pf_recovery_required', network, i, k, Gnode_parent, struct());
                    [network, Gnode_parent] = apply_vcls(network, settings, Gnode_parent, i, k);
                    conditions_changed = 1;
                end
            end
            
            %% UFLS / OFGS
            
            % PF converged
            if network.success && ~conditions_changed

                sum_d = sum(network.bus(:, PD));

                dG = sum(network.gen(:, PG)) - sum(network_prev.gen(:, PG));
                
                gens = find(network.gen(:, GEN_STATUS) > 0);
                sum_g = sum(network.gen(gens, PG));
                sum_gmax = sum(network.gen(gens, PMAX));
                observe(settings, 'before_frequency', network, i, k, Gnode_parent, struct('delta_pg_mw', dG, 'load_mw', sum_d, 'pg_mw', sum_g, 'pmax_mw', sum_gmax));

                % generation increased
                if dG > 0 && sum_d > 0

                    % change within tolerance and doesn't exceed limits
                    if round(sum_gmax, 2) >= round(sum_g, 2) && (dG <= settings.dP_limit * (sum_g - dG) || dG < 1)
                    %if all(round(network.gen(gens, PMAX), 2) >= round(network.gen(gens, PG), 2)) && (dG <= settings.dP_limit * (sum_g - dG) || dG < 1)
                        
                        if settings.verbose
                            fprintf(repmat(' ', 1, i - k))
                            fprintf(' Demand increased by %.1f%% (limit is %.1f%%) and generation capacity is met. Distribute slack generation.\n', dG / (sum_g - dG) * 100, settings.dP_limit * 100);
                        end
                        
                    % changes outside tolerance or limits exceeded
                    else
                        % apply UFLS
                        sum_gtarget = min(sum_gmax, (sum_g - dG) * (1 + settings.dP_limit));
                        
                        % calculate how much load can be supplied including
                        % overhead factor
                        ls_factor = sum_gtarget / (1 + settings.P_overhead) / sum_d;
                        
                        % if losses are high compared to demand, set to 50%
                        ls_factor = round(ls_factor, 5);
                        if ls_factor >= 1
                            ls_factor = 0;
                        end
                        
                        if research_rules(settings)
                            ls_factor = max(0, min(1, sum_gtarget / max(sum_g, (1 + settings.P_overhead) * sum_d)));
                        end
                        if ~research_rules(settings) || ls_factor < 1
                            ufls_bus_rows = network.bus_id(any(network.bus(:, [PD QD]) ~= 0, 2));
                            network.bus(:, [PD QD]) = ls_factor * network.bus(:, [PD QD]);
                            network.bus_ufls(:, i) = 1 - ls_factor;
                            observe(settings, 'action_applied', network, i, k, Gnode_parent, struct('type', 'UFLS', 'bus_rows', ufls_bus_rows, 'load_before_mw', sum_d, 'fraction', 1-ls_factor, 'load_after_mw', sum(network.bus(:, PD))));
                        
                            network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
                            network.pf_count = network.pf_count + 1;

                            conditions_changed = 1;

                            if settings.verbose
                                fprintf(repmat(' ', 1, i - k))
                                fprintf(' Demand increased by %.1f%% (limit is %.1f%%) or generation capacity is not met. Perform underfrequency load shedding of %.1f%%.\n', dG / (sum_g - dG) * 100, settings.dP_limit * 100, (1 - ls_factor) * 100);
                            end
                        
                            Gnode_name = get_hash();
                            network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                            observe_node(settings, network, i, k, Gnode_name, '');
                            network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'UFLS'}, (1 - ls_factor), 1, (1 - ls_factor) * sum_d, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                            observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'UFLS', 'target', Gnode_name, 'bus_rows', ufls_bus_rows, 'load_before_mw', sum_d, 'fraction', 1-ls_factor, 'load_after_mw', sum(network.bus(:, PD))));
                            Gnode_parent = Gnode_name;
                        end
                    end

                % dSlack < 0, demand decreased
                elseif dG < 0
                    
                    % change within tolerance
                    if -dG <= settings.dP_limit * (sum_g - dG)

                        if settings.verbose
                            fprintf(repmat(' ', 1, i - k))
                            fprintf(' Demand decreased by %.1f%% (limit is %.1f%%). Distribute slack generation.\n', -dG / (sum_g - dG) * 100, settings.dP_limit * 100);
                        end
                    
                    % changes outside tolerance
                    else
                        % apply OFGS
                        
                        % determine what generators to shed
                        if research_rules(settings)
                            [~, ranks] = sort(network.gen(gens, PMAX));
                            ind = gens(ranks);
                        else
                            [~, ind] = sort(network.gen(:, PMAX) ./ network.gen(:, GEN_STATUS));
                        end
                        
                        gens_to_shed = find(cumsum(network.gen(ind, PG)) > -dG, 1) - 1;
                        if gens_to_shed == 0
                            gens_to_shed = 1;
                        elseif isempty(gens_to_shed)
                            gens_to_shed = 1;
                        end
                        
                        network.gen(ind(1:gens_to_shed), [PG QG GEN_STATUS]) = zeros(gens_to_shed, 3);
                        network.gen_tripped(ind(1:gens_to_shed), i) = 1;
                        observe(settings, 'action_applied', network, i, k, Gnode_parent, struct('type', 'OFGS', 'gen_rows', network.gen_id(ind(1:gens_to_shed)), 'load_after_mw', sum(network.bus(:, PD))));
                        
                        buses_with_active_generation = unique(network.gen(network.gen(:, GEN_STATUS) == 1, GEN_BUS));
                        pv_buses = network.bus(network.bus(:, BUS_TYPE) == PV, BUS_I);
                        network.bus(ismember(network.bus(:, BUS_I), setdiff(pv_buses, buses_with_active_generation)), BUS_TYPE) = PQ;
                        
                        network = add_reference_bus(network);
                        
                        if ~isempty(find(network.gen(:, GEN_STATUS) == 1, 1))
                            network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
                            network.pf_count = network.pf_count + 1;
                        end

                        conditions_changed = 1;

                        if settings.verbose
                            fprintf(repmat(' ', 1, i - k))
                            fprintf(' Demand decreased by %.1f%% (limit is %.1f%%). Tripping %d smallest generators.\n', -(dG / (sum_g - dG)) * 100, settings.dP_limit * 100, gens_to_shed);
                        end
                        
                        Gnode_name = get_hash();
                        network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                        observe_node(settings, network, i, k, Gnode_name, '');
                        ofgs_weight = length(gens_to_shed);
                        if research_rules(settings)
                            ofgs_weight = gens_to_shed;
                        end
                        network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'OFGS'}, ofgs_weight, size(network.gen, 1), NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                        observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'OFGS', 'target', Gnode_name, 'gen_rows', network.gen_id(ind(1:gens_to_shed)), 'load_after_mw', sum(network.bus(:, PD))));
                        Gnode_parent = Gnode_name;
                    end
                end
            end
            
            
            % proceed with further protection mechanisms only if conditions
            % haven't changed. Otherwise recalculate PF
            if ~conditions_changed
                
                % get exceeded branches, buses and generators
                exceeded_lines = find(round(mean([sqrt(network.branch(:, PF).^2 + network.branch(:, QF).^2) sqrt(network.branch(:, PT).^2 + network.branch(:, QT).^2)], 2), 5) > round(network.branch(:, RATE_A) * 1.01, 5));
                exceeded_buses = find(network.bus(:, BUS_TYPE) ~= NONE & (round(network.bus(:, VM), 3) < network.bus(:, VMIN)) & (network.bus(:, PD) > 0 | network.bus(:, QD) > 0));
                exceeded_gens_p = find(round(network.gen(:, PG), 5) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1);
                exceeded_gens_q = find(round(network.gen(:, QG) - network.gen(:, QMIN), 5) < -abs(settings.Q_tolerance * network.gen(:, QMIN)) | round(network.gen(:, QG) - network.gen(:, QMAX), 5) > abs(settings.Q_tolerance * network.gen(:, QMAX)));
                
                if research_rules(settings)
                    exceeded_lines = exceeded_lines(network.branch(exceeded_lines, BR_STATUS) == 1);
                    exceeded_gens_q = intersect(exceeded_gens_q, gens);
                    if settings.uvls_per_step == 0 || settings.uvls_max_steps == 0
                        exceeded_buses = [];
                    end
                    if ~isempty(exceeded_gens_q) && size(network.bus, 1) == 1
                        q_total = sum(network.gen(gens,QG));
                        q_limited = min(max(q_total,sum(network.gen(gens,QMIN))),sum(network.gen(gens,QMAX)));
                        q_load = network.bus(1,QD);
                        xl_retained = 1;
                        if q_load ~= 0
                            xl_retained = max(0,min(1,1 + (q_limited-q_total)/q_load));
                        end
                        if xl_retained >= 1
                            observe(settings, 'protection_blocked', network, i, k, Gnode_parent, ...
                                struct('type','XL','reason','no_reactive_load_reduction', ...
                                'gen_rows',network.gen_id(exceeded_gens_q)));
                            exceeded_gens_q = [];
                        end
                    end
                end
                observe(settings, 'before_limit_actions', network, i, k, Gnode_parent, struct('branch_rows', network.branch_id(exceeded_lines), 'bus_rows', network.bus_id(exceeded_buses), 'low_p_gen_rows', network.gen_id(exceeded_gens_p), 'xl_gen_rows', network.gen_id(exceeded_gens_q)));
                %% O/UXL
                
                % exceeded generator Q limits
                if ~isempty(exceeded_gens_q)
                    xl_load_before = sum(network.bus(:, PD));
                    % O/UXL
                    
                    if size(network.bus, 1) == 1
                        if research_rules(settings)
                            ls_factor = xl_retained;
                        else
                            ls_factor = sum(network.gen(gens, QMAX)) / sum(network.gen(gens, QG));
                        
                            if ls_factor < 0
                                ls_factor = sum(network.gen(gens, QMIN)) / sum(network.gen(gens, QG));
                            end
                        end
                        
                        network.bus(:, [PD QD]) = ls_factor * network.bus(:, [PD QD]);
                    else
                        % convert buses to PQ
                        network.bus(network.bus(:, BUS_TYPE) ~= NONE & ismember(network.bus(:, BUS_I), network.gen(exceeded_gens_q, GEN_BUS)), BUS_TYPE) = PQ;

                        % set Q output to closest limit
                        network.gen(intersect(exceeded_gens_q, find(network.gen(:, QG) < network.gen(:, QMIN))), QG) = network.gen(intersect(exceeded_gens_q, find(network.gen(:, QG) < network.gen(:, QMIN))), QMIN);
                        network.gen(intersect(exceeded_gens_q, find(network.gen(:, QG) > network.gen(:, QMAX))), QG) = network.gen(intersect(exceeded_gens_q, find(network.gen(:, QG) > network.gen(:, QMAX))), QMAX);
                    end
                    
                    if settings.verbose
                        fprintf(repmat(' ', 1, i - k))
                        fprintf(' Q outside limits at generators at buses');
                        fprintf(repmat(' %d', 1, length(exceeded_gens_q)), network.gen(exceeded_gens_q, GEN_BUS));
                        fprintf('\n');
                    end
                    
                    if isempty(Gnode_name)
                        Gnode_name = get_hash();
                        network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                        observe_node(settings, network, i, k, Gnode_name, '');
                    end
                    network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'XL'}, length(exceeded_gens_q), size(network.gen, 1), NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                    observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'XL', 'target', Gnode_name, 'gen_rows', network.gen_id(exceeded_gens_q), 'load_before_mw', xl_load_before, 'load_after_mw', sum(network.bus(:, PD))));
                end
                
                %% ULGT
                
                % exceeded lower generator P limit
                if ~isempty(exceeded_gens_p)
                    % ULGT
                    
                    network.gen(exceeded_gens_p, [PG QG GEN_STATUS]) = zeros(length(exceeded_gens_p), 3);
                    
                    network.gen_tripped(exceeded_gens_p, i) = 1;
                    observe(settings, 'action_applied', network, i, k, Gnode_parent, struct('type', 'ULGT', 'gen_rows', network.gen_id(exceeded_gens_p), 'load_after_mw', sum(network.bus(:, PD))));

                    buses_with_active_generation = unique(network.gen(network.gen(:, GEN_STATUS) == 1, GEN_BUS));
                    pv_buses = network.bus(network.bus(:, BUS_TYPE) == PV, BUS_I);
                    network.bus(ismember(network.bus(:, BUS_I), setdiff(pv_buses, buses_with_active_generation)), BUS_TYPE) = PQ;

                    network = add_reference_bus(network);
                    
                    if settings.verbose
                        fprintf(repmat(' ', 1, i - k))
                        fprintf(' Generators at buses tripped due to underload');
                        fprintf(repmat(' %d', 1, length(exceeded_gens_p)), network.gen(exceeded_gens_p, GEN_BUS));
                        fprintf('\n');
                    end
                    
                    if isempty(Gnode_name)
                        Gnode_name = get_hash();
                        network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                        observe_node(settings, network, i, k, Gnode_name, '');
                    end
                    network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'ULGT'}, length(exceeded_gens_p), size(network.gen, 1), NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                    observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'ULGT', 'target', Gnode_name, 'gen_rows', network.gen_id(exceeded_gens_p), 'load_after_mw', sum(network.bus(:, PD))));
                end
                
                %% UVLS
                
                % exceeded buses
                if ~isempty(exceeded_buses)
                    % UVLS

                    if settings.verbose
                        fprintf(repmat(' ', 1, i - k))
                        fprintf(' Voltage outside limits at buses');
                        fprintf(repmat(' %d', 1, length(exceeded_buses)), network.bus(exceeded_buses, BUS_I));
                        fprintf('\n');
                    end

                    % calculate how often uvls has been applied at each bus
                    uvls_steps_applied = sum(network.bus_uvls ~= 0, 2);
                    if research_rules(settings)
                        uvls_steps_applied = network.uvls_steps;
                    end

                    % apply undervoltage load shedding
                    buses_uvls_apply = intersect(exceeded_buses, find(uvls_steps_applied < settings.uvls_max_steps));
                    
                    load_initial = sum(network.bus(:, PD));

                    if ~isempty(buses_uvls_apply)
                        network.bus_uvls(buses_uvls_apply, i) = (settings.uvls_per_step ./ (1 - settings.uvls_per_step * uvls_steps_applied(buses_uvls_apply)));
                        
                        network.bus(buses_uvls_apply, [PD QD]) = (1 - network.bus_uvls(buses_uvls_apply, i)) .* network.bus(buses_uvls_apply, [PD QD]);

                        if settings.verbose
                            fprintf(repmat(' ', 1, i - k))
                            fprintf(' Undervoltage load shedding applied at buses');
                            fprintf(repmat(' %d', 1, length(buses_uvls_apply)), network.bus(buses_uvls_apply, BUS_I));
                            fprintf('\n');
                        end
                    end

                    step_counts = sum(network.bus_uvls ~= 0, 2);
                    if research_rules(settings)
                        network.uvls_steps(buses_uvls_apply) = network.uvls_steps(buses_uvls_apply) + 1;
                        step_counts = network.uvls_steps;
                    end
                    % trip buses with exceeded uvls steps
                    buses_uvls_exceeded = intersect(exceeded_buses, setdiff(find(step_counts >= settings.uvls_max_steps), buses_uvls_apply));

                    if ~isempty(buses_uvls_exceeded)
                        network.bus(buses_uvls_exceeded, PD) = 0;
                        network.bus(buses_uvls_exceeded, QD) = 0;
                        
                        network.bus_uvls(buses_uvls_exceeded, i) = 1;

                        if settings.verbose
                            fprintf(repmat(' ', 1, i - k))
                            fprintf(' Loads tripped due to undervoltage at buses');
                            fprintf(repmat(' %d', 1, length(buses_uvls_exceeded)), network.bus(buses_uvls_exceeded, BUS_I));
                            fprintf('\n');
                        end
                    end
                    
                    if ~isempty(buses_uvls_apply) || ~isempty(buses_uvls_exceeded)
                        if isempty(Gnode_name)
                            Gnode_name = get_hash();
                            network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                            observe_node(settings, network, i, k, Gnode_name, '');
                        end
                        network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'UVLS'}, length(buses_uvls_apply) + length(buses_uvls_exceeded), size(network.bus, 1), load_initial - sum(network.bus(:, PD)), 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                        observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'UVLS', 'target', Gnode_name, 'bus_rows', network.bus_id([buses_uvls_apply(:); buses_uvls_exceeded(:)]), 'stepped_bus_rows', network.bus_id(buses_uvls_apply), 'load_before_mw', load_initial, 'load_after_mw', sum(network.bus(:, PD))));
                    end
                end
                
                %% OLP
                
                % exceeded lines
                if ~isempty(exceeded_lines)
                    % OLP
                    
                    network.branch(exceeded_lines, BR_STATUS) = 0;
                    network.branch_tripped(exceeded_lines, i) = 1;
                    observe(settings, 'action_applied', network, i, k, Gnode_parent, struct('type', 'OL', 'branch_rows', network.branch_id(exceeded_lines), 'load_after_mw', sum(network.bus(:, PD))));

                    if settings.verbose
                        fprintf(repmat(' ', 1, i - k))
                        fprintf(' Exceeded line ratings:');
                        fprintf(repmat(' %d-%d', 1, length(exceeded_lines)), [network.branch(exceeded_lines, 1) network.branch(exceeded_lines, 2)].');
                        fprintf('\n');
                    end
                    
                    if isempty(Gnode_name)
                        Gnode_name = get_hash();
                        network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
                        observe_node(settings, network, i, k, Gnode_name, '');
                    end
                    network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'OL'}, length(exceeded_lines), size(network.branch, 1), NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
                    observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'OL', 'target', Gnode_name, 'branch_rows', network.branch_id(exceeded_lines), 'load_after_mw', sum(network.bus(:, PD))));
                end
                
                if ~isempty(Gnode_name)
                    Gnode_parent = Gnode_name;
                end
            end
            
            if settings.verbose
                fprintf('\n');
            end
            
            %% recursion            
            
            network.load(i) = sum(network.bus(:, PD));
            network.G.Nodes.Load(findnode(network.G, Gnode_parent)) = sum(network.bus(:, PD));
            
            observe(settings, 'after_actions', network, i, k, Gnode_parent, struct('load_mw', sum(network.bus(:, PD))));
            intervention_applied = false;
            if network.success && has_demand(network, settings, PD, QD)
                [network, Gnode_parent, intervention_applied] = controlled_opening(network, settings, i, k, Gnode_parent);
            end
            % cascade continues
            if intervention_applied || has_demand(network, settings, PD, QD) && (conditions_changed || ~isempty(exceeded_lines) || ~isempty(exceeded_buses) || ~isempty(exceeded_gens_p) || ~isempty(exceeded_gens_q))
                % INDUCTION CASE
                network = apply_recursion(network, settings, i + 1, k + 1, Gnode_parent);
                
            % cascade halted or no loads
            else
                % BASE CASE
                network.load(i:end) = sum(network.bus(:, PD));
                
                if network.success == 1
                    network.G.Nodes.Type(findnode(network.G, Gnode_parent)) = {'success'};
                    observe(settings, 'graph_success', network, i, k, Gnode_parent, struct());
                end
            end
        end
    end
end

function hash = get_hash
    symbols = ['a':'z' 'A':'Z' '0':'9'];
    stLength = 20;
    nums = randi(numel(symbols),[1 stLength]);
    hash = symbols (nums);
end

function [network, tripped_lines] = trip_nodes(network, nodes)
% TRIP_NODES deactivates the nodes with the specified bus numbers, sets the
% fixed demand to 0 and trips all branches connected to the nodes.

    define_constants;

    % set bus type to isolated
    network.bus(ismember(network.bus(:, BUS_I), nodes), BUS_TYPE) = NONE;
    
    % set fixed demand to 0
    network.bus(ismember(network.bus(:, BUS_I), nodes), PD) = 0;
    network.bus(ismember(network.bus(:, BUS_I), nodes), QD) = 0;
    
    % trip generators
    network.gen(ismember(network.gen(:, GEN_BUS), nodes), GEN_STATUS) = 0;
    
    % trip branches
    network.branch(ismember(network.branch(:, F_BUS), nodes), BR_STATUS) = 0;
    network.branch(ismember(network.branch(:, T_BUS), nodes), BR_STATUS) = 0;
    
    tripped_lines = [find(ismember(network.branch(:, F_BUS), nodes)); find(ismember(network.branch(:, T_BUS), nodes))];
end

function network = distribute_slack(network, network_prev, settings, i, k, Gnode_parent)
% DISTRIBUTE_SLACK distributes generation at slack bus to all generators
% depending on their generation capacity.

    define_constants;
    
    % find all active generators
    gens = find(network.gen(:, GEN_STATUS) > 0);
    
    % find the slack generators
    slack_gen = get_slack_gen(network);
    
    % determine the change in slack generation since previous generation
    if research_rules(settings)
        if ~network.success
            return
        end
        swing = network.gen(slack_gen,PG)-network_prev.gen(slack_gen,PG);
        if abs(swing) >= 1
            solved = network.gen(gens,PG);
            scheduled = solved;
            scheduled(gens==slack_gen) = network_prev.gen(slack_gen,PG);
            dispatched = accfm_bounded_dispatch(scheduled, network.gen(gens,PMIN), ...
                network.gen(gens,PMAX), sum(solved));
            if any(abs(dispatched-solved) > 1e-8)
                network.gen(gens,PG) = dispatched;
                network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
                network.pf_count = network.pf_count + 1;
            end
        end
        return
    end
    slack_change = network.gen(slack_gen, PG) - network_prev.gen(slack_gen, PG);
    
    % accept a small change in slack generation without distribution
    if abs(slack_change) < 1
        return
    end
    
    % determines the share of each generator on the entire capacity
    factors = network.gen(gens, PMAX) / sum(network.gen(gens, PMAX));
    
    % the generation change for each generator
    delta = factors * slack_change;

    % apply the change
    network.gen(gens, PG) = network.gen(gens, PG) + delta;
    
    % run a power flow
    network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
    network.pf_count = network.pf_count + 1;

    % it might be that some generators now exceed their capacity
    while ~isempty(find(network.gen(:, PG) > network.gen(:, PMAX), 1)) || ~isempty(find(network.gen(:, PG) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, 1))
        % this is the total exceeding generation
        surplus = sum(network.gen(network.gen(:, PG) > network.gen(:, PMAX), PG) - network.gen(network.gen(:, PG) > network.gen(:, PMAX), PMAX));
        
        % this is the total missing generation
        deficit = -sum(network.gen(network.gen(:, PG) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PG) - network.gen(network.gen(:, PG) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PMIN));
        
        % set the generators that exceed their capacity to their maximum
        % output
        network.gen(network.gen(:, PG) > network.gen(:, PMAX), PG) = network.gen(network.gen(:, PG) > network.gen(:, PMAX), PMAX);
        
        % set the generators that fall below their capacity to their
        % minimum output
        network.gen(network.gen(:, PG) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PG) = network.gen(network.gen(:, PG) < network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PMIN);

        % the overhead generation is shared over the remaining generators
        sp_factor = surplus / sum(network.gen(network.gen(:, PG) < network.gen(:, PMAX), PG));
        if sp_factor > 0
            network.gen(network.gen(:, PG) < network.gen(:, PMAX), PG) = round((1 + sp_factor) * network.gen(network.gen(:, PG) < network.gen(:, PMAX), PG), 4);
        end
        
        % the deficit generation is shared over the remaining generators
        df_factor = deficit / sum(network.gen(network.gen(:, PG) > network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PG));
        if df_factor > 0
            network.gen(network.gen(:, PG) > network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PG) = round((1 + df_factor) * network.gen(network.gen(:, PG) > network.gen(:, PMIN) & network.gen(:, GEN_STATUS) == 1, PG), 4);
        end
        
        % this is repeated until there is no exceeding generation
    end

    % run another power flow
    network = observed_pf(network, settings, i, k, Gnode_parent, 'ac_pf');
    network.pf_count = network.pf_count + 1;
end

function slack_gen = get_slack_gen(network)
% GET_SLACK_GEN returns the indices of the slack generators

    define_constants;

    % find all slack buses
    slack_bus = network.bus(network.bus(:, BUS_TYPE) == REF, BUS_I);
    
    slack_gen = zeros(size(slack_bus));
    
    % find all active generators and their buses
    on = find(network.gen(:, GEN_STATUS) > 0);
    gbus = network.gen(on, GEN_BUS);
    
    % go through every slack bus
    for k = 1:length(slack_bus)
        % the slack generator is the first active generator
        temp = find(gbus == slack_bus(k));
        slack_gen(k) = on(temp(1));
    end
end

function [network, Gnode_parent] = apply_vcls(network, settings, Gnode_parent, i, k)
% APPLY_VLCS tries to make an unsolvable power flow solvable by applying
% voltage collapse load shedding
% 
% There are two reasons why a power flow might not be solvable: Q limits 
% exceeded or voltage collapse. This function runs an OPF to find the loads
% that need to be shed in order to make the power flow solvable again.
    
    define_constants;

    % make a copy of the network, get total load
    network_disp = network;
    load_initial = sum(network.bus(:, PD));

    % ignore line constraints
    network_disp.branch(:, RATE_A) = 0;

    % reduce lower voltage limit
    network_disp.bus(:, VMIN) = 0.2;
    
    % if there is no slack bus, set maximum bus voltage to current
    % voltage. This might be the result of previous O/UXL
    if isempty(find(network_disp.bus(:, BUS_TYPE) == REF, 1))
        network_disp.bus(:, VMAX) = network_disp.bus(:, VM);
        network_disp.gen(network_disp.gen(:, QG) <= network_disp.gen(:, QMIN), [QMIN QMAX]) = network_disp.gen(network_disp.gen(:, QG) <= network_disp.gen(:, QMIN), [QMIN QMIN]);
        network_disp.gen(network_disp.gen(:, QG) >= network_disp.gen(:, QMAX), [QMIN QMAX]) = network_disp.gen(network_disp.gen(:, QG) >= network_disp.gen(:, QMAX), [QMAX QMAX]);
    end

    % force a slack bus to be present
    network_disp = add_reference_bus(network_disp, 1);

    % convert all loads to dispatchable loads
    network_disp = load2disp(network_disp);

    % run OPF and adjust network
    [network, Gnode_parent, opf_success] = apply_opf(network, network_disp, settings, Gnode_parent, i, k);

    % OPF did not converge
    if opf_success == 0 && any(network_disp.gen(:, PMIN) > 0)
        
        % disable generator PMIN limits
        network_disp.gen(network_disp.gen(:, 10) > 0, PMIN) = 0;
        
        % run OPF and adjust network
        [network, Gnode_parent, opf_success] = apply_opf(network, network_disp, settings, Gnode_parent, i, k);
    end
    
    % remove shunt devices if OPF still doesn't converge
    if opf_success == 0
        
        % remove shunt devices
        network_disp.bus(:, BS) = 0;
        
        network_no_shunt = network;
        network_no_shunt.bus(:, BS) = 0;
        
        % run OPF and adjust network
        [network_no_shunt, Gnode_parent, opf_success] = apply_opf(network_no_shunt, network_disp, settings, Gnode_parent, i, k);
        
        if opf_success == 1
            
            if settings.verbose
                fprintf(repmat(' ', 1, i - k))
                fprintf(' Tripping shunt devices');
                fprintf('\n');
            end
            
            shunt_bus_rows = network.bus_id(network.bus(:, BS) ~= 0);
            shunt_devices = length(find(network.bus(:, BS)));
            network = network_no_shunt;
            
            Gnode_name = get_hash();
            network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
            observe_node(settings, network, i, k, Gnode_name, '');
            network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'SH'}, shunt_devices, shunt_devices, NaN, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
            observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'SH', 'target', Gnode_name, 'bus_rows', shunt_bus_rows, 'load_after_mw', sum(network.bus(:, PD))));
            Gnode_parent = Gnode_name;
        end
    end
    
    % if it still doesn't converge, then trip the island
    if opf_success == 0
        % trip island
        if settings.verbose
            fprintf(repmat(' ', 1, i - k))
            fprintf(' OPF failed. Check constraints. Island tripped (%d buses).\n', size(network_disp.bus, 1));
        end

        opf_trip_reason = 'recovery_attempts_exhausted';
        network = trip_nodes(network, network.bus(:, BUS_I));
        network.bus_tripped(:, i) = 1;

        Gnode_name = get_hash();
        network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {'failure'}, 0, 0, 0, 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
        observe_node(settings, network, i, k, Gnode_name, 'failure');
        network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'OPF'}, 1, load_initial, load_initial, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
        observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'OPF', 'target', Gnode_name, 'bus_rows', network.bus_id, 'reason', opf_trip_reason, 'load_before_mw', load_initial, 'load_after_mw', sum(network.bus(:, PD))));
        Gnode_parent = Gnode_name;
    end
end

function [network, Gnode_parent, opf_success] = apply_opf(network, network_disp, settings, Gnode_parent, i, k)
% APPLY_OPF runs an optimal power flow on the modified (dispatchable)
% network_disp and applies any load shedding that occured to network

    define_constants;
    
    load_initial = sum(network.bus(:, PD));

    % use a faster OPF solver if available
    if have_fcn('ipopt')
        results_disp = observed_opf(network_disp, mpoption(settings.mpopt, 'opf.ac.solver', 'IPOPT'), settings, network, i, k, Gnode_parent);
    else
        results_disp = observed_opf(network_disp, settings.mpopt, settings, network, i, k, Gnode_parent);
    end
    
    opf_success = results_disp.success;

    % OPF converged
    if results_disp.success == 1

        % keep bus voltages and reference bus
        network.bus(:, [BUS_TYPE VM VA]) = results_disp.bus(:, [BUS_TYPE VM VA]);

        % determine which loads to shed
        loads_shed = find(results_disp.gen(:, PMIN) < 0 & round(results_disp.gen(:, PG)) > round(results_disp.gen(:, PMIN)));
        
        ls = 0;
        if ~isempty(loads_shed)

            % apply VCLS
            ls = 1 - sum(-results_disp.gen(results_disp.gen(:, PMIN) < 0, PG)) / sum(-results_disp.gen(results_disp.gen(:, PMIN) < 0, PMIN));

            observe(settings, 'vcls_write', network, i, k, Gnode_parent, vcls_write_detail(network, results_disp, BUS_I, GEN_BUS, PMIN, PD));
            network.bus_uvls(ismember(network.bus(:, BUS_I), results_disp.gen(results_disp.gen(:, PMIN) < 0, GEN_BUS)), i) = 1 + results_disp.gen(results_disp.gen(:, PMIN) < 0, PG) ./ network.bus(ismember(network.bus(:, BUS_I), results_disp.gen(results_disp.gen(:, PMIN) < 0, GEN_BUS)), PD);

            network.bus(ismember(network.bus(:, BUS_I), results_disp.gen(results_disp.gen(:, PMIN) < 0, GEN_BUS)), PD) = -results_disp.gen(results_disp.gen(:, PMIN) < 0, PG);
            network.bus(ismember(network.bus(:, BUS_I), results_disp.gen(results_disp.gen(:, PMIN) < 0, GEN_BUS)), QD) = -results_disp.gen(results_disp.gen(:, PMIN) < 0, QG);

            if settings.verbose
                fprintf(repmat(' ', 1, i - k))
                fprintf(' Loads shed (%.2f%%) due to voltage collapse at buses', ls * 100);
                fprintf(repmat(' %d', 1, length(loads_shed)), results_disp.gen(loads_shed, GEN_BUS));
                fprintf('\n');
            end
        end

        shed_bus_numbers = [];
        if ~isempty(loads_shed)
            dispatchable = results_disp.gen(:, PMIN) < 0;
            changed = dispatchable & (abs(results_disp.gen(:, PG) - results_disp.gen(:, PMIN)) > 1e-6);
            shed_bus_numbers = results_disp.gen(changed, GEN_BUS);
        end
        results_disp.gen(results_disp.gen(:, PMIN) < 0, :) = [];

        % keep new voltages and generator outputs
        network.gen(:, [PG QG VG]) = results_disp.gen(:, [PG QG VG]);

        % run PF with the new settings to see if it converges now
        result = observed_pf(network, settings, i, k, Gnode_parent, 'verification_pf');
        network.pf_count = network.pf_count + 1;

        if result.success
            % yes: proceed

            Gnode_name = get_hash();
            network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {''}, sum(network.bus(:, PD)), length(find(network.gen(:, GEN_STATUS) == 1)), length(find(network.branch(:, BR_STATUS) == 1)), 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
            observe_node(settings, network, i, k, Gnode_name, '');
            network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'VC'}, ls, load_initial, ls * load_initial, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
            observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'VC', 'target', Gnode_name, 'bus_rows', network.bus_id(ismember(network.bus(:, BUS_I), shed_bus_numbers)), 'load_before_mw', load_initial, 'load_after_mw', sum(network.bus(:, PD))));
            Gnode_parent = Gnode_name;
        else
            % no: trip islands
            % trip island
            if settings.verbose
                fprintf(repmat(' ', 1, i - k))
                fprintf(' OPF converged but PF does not converge. Island tripped (%d buses).\n', size(network_disp.bus, 1));
            end

            opf_trip_reason = 'verification_pf_failed';
            network = trip_nodes(network, network.bus(:, BUS_I));
            network.bus_tripped(:, i) = 1;

            Gnode_name = get_hash();
            network.G = addnode(network.G, table({Gnode_name}, size(network.bus, 1), {'failure'}, 0, 0, 0, 'VariableNames', {'Name', 'Buses', 'Type', 'Load', 'Generators', 'Lines'}));
            observe_node(settings, network, i, k, Gnode_name, 'failure');
            network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'OPF'}, 1, load_initial, load_initial, 'VariableNames', {'EndNodes', 'Type', 'Weight', 'Base', 'LS'}));
            observe(settings, 'action', network, i, k, Gnode_parent, struct('type', 'OPF', 'target', Gnode_name, 'bus_rows', network.bus_id, 'reason', opf_trip_reason, 'load_before_mw', load_initial, 'load_after_mw', sum(network.bus(:, PD))));
            Gnode_parent = Gnode_name;
        end
        
    end
end

function network = add_reference_bus( network, ignore_type )
% ADD_REFERENCE_BUS makes sure there is a reference bus in every island. If
% there is no reference bus in an island, the bus with the biggest
% generator is marked as reference bus.

    % define MATPOWER constants
    define_constants;
    
    if ~exist('ignore_type', 'var')
        ignore_type = 0;
    end

    [groups, isolated] = find_islands(network);
    
    % go through every island
    for i = 1:size(groups, 2)
        ref_bus = intersect(network.bus(groups{i}, BUS_I), network.bus(network.bus(:, BUS_TYPE) == REF, BUS_I));
        
        % if there is no reference bus in an island
        %if size(network.bus(network.bus(groups{i}, BUS_TYPE) == REF), 1) == 0

        if length(ref_bus) == 1
            %ref_bus = network.bus(network.bus(:, BUS_TYPE) == REF, BUS_I);
            %ref_bus = network.bus(groups{i}(network.bus(groups{i}, BUS_TYPE) == REF), BUS_I);
            gens = find(ismember(network.gen(:, GEN_BUS), network.bus(groups{i}, BUS_I)) & ismember(network.gen(:, GEN_BUS), ref_bus) & network.gen(:, GEN_STATUS) == 1, 1);
            
            % there is no active generator at the ref bus
            if isempty(gens)
                %network.bus(network.bus(:, BUS_TYPE) == REF, BUS_TYPE) = PQ;
                network.bus(ismember(network.bus(:, BUS_I), ref_bus), BUS_TYPE) = PQ;
                network = add_reference_bus(network, 1);
            end
        else
            network.bus(ismember(network.bus(:, BUS_I), ref_bus), BUS_TYPE) = PV;
        end
        
        ref_bus = intersect(network.bus(groups{i}, BUS_I), network.bus(network.bus(:, BUS_TYPE) == REF, BUS_I));
        
        if isempty(ref_bus)
            
            % get all active and generating buses in this island
            gens = find(ismember(network.gen(:, GEN_BUS), network.bus(groups{i}, BUS_I)) & network.gen(:, GEN_STATUS) == 1);
            gen_bus = unique(network.gen(gens, GEN_BUS));
            
            if ~ignore_type
                % only take generators at PV buses
                gen_bus = gen_bus(network.bus(ismember(network.bus(:, BUS_I), gen_bus), BUS_TYPE) == PV);
            end
            
            bus_summed_generation = accumarray(network.gen(gens, GEN_BUS), network.gen(gens, PMAX));
            bus_summed_generation = bus_summed_generation(gen_bus);
            
            % get the generator with the highest capacity
            [~, max_gen_bus] = max(bus_summed_generation);
            
            if length(max_gen_bus) == 1

                % make it reference bus
                network.bus(network.bus(:, BUS_I) == gen_bus(max_gen_bus), BUS_TYPE) = REF;

            end
        end
    end
    
    % make all isolated but active nodes reference
    inactive = network.bus(:, BUS_TYPE) == NONE;
    network.bus(isolated, BUS_TYPE) = REF;
    network.bus(inactive, BUS_TYPE) = NONE;
end


function [network, parent, applied] = controlled_opening(network, settings, i, k, parent)
    applied = false;
    if ~isfield(settings,'intervention') || settings.intervention.generation ~= i
        return
    end
    define_constants;
    order = settings.intervention;
    row = find(network.branch_id==order.branch_row & network.branch(:,BR_STATUS)==1);
    if isempty(row)
        return
    end
    detail = struct('branch_rows',order.branch_row,'load_after_mw',sum(network.bus(:,PD)));
    observe(settings,'intervention_checkpoint',network,i,k,parent,detail);
    if strcmp(order.mode,'control')
        return
    end
    network.branch(row,[BR_STATUS PF QF PT QT]) = 0;
    detail.type = 'INT';
    observe(settings,'action_applied',network,i,k,parent,detail);

    node = get_hash();
    network.G = addnode(network.G,table({node},size(network.bus,1),{''},detail.load_after_mw, ...
        nnz(network.gen(:,GEN_STATUS)==1),nnz(network.branch(:,BR_STATUS)==1), ...
        'VariableNames',{'Name','Buses','Type','Load','Generators','Lines'}));
    observe_node(settings,network,i,k,node,'');
    network.G = addedge(network.G,table({parent node},{'INT'},1,size(network.branch,1),NaN, ...
        'VariableNames',{'EndNodes','Type','Weight','Base','LS'}));
    detail.target = node;
    observe(settings,'action',network,i,k,parent,detail);
    parent = node;
    applied = true;
end

function enabled = research_rules(settings)
    enabled = isfield(settings,'protection_model') && strcmp(settings.protection_model,'research');
end

function exists = has_demand(network, settings, pd, qd)
    exists = sum(network.bus(:,pd)) > 0 || ...
        (research_rules(settings) && any(network.bus(:,qd) ~= 0));
end

function result = observed_pf(network, settings, i, k, parent, stage)
    observe(settings, [stage '_input'], network, i, k, parent, struct());
    try
        result = runpf(network, settings.mpopt);
    catch err
        observe(settings, [stage '_exception'], network, i, k, parent, ...
            struct('identifier', err.identifier, 'message', err.message, 'success', false));
        rethrow(err);
    end
    observe(settings, stage, result, i, k, parent, struct('success', logical(result.success)));
end

function result = observed_opf(network_disp, options, settings, island, i, k, parent)
    observe(settings, 'before_recovery_opf', island, i, k, parent, ...
        struct('solver', options.opf.ac.solver), network_disp);
    try
        result = runopf(network_disp, options);
    catch err
        observe(settings, 'recovery_opf_exception', island, i, k, parent, ...
            struct('identifier', err.identifier, 'message', err.message, 'success', false));
        rethrow(err);
    end
    if ~isfield(settings, 'observer')
        return
    end
    define_constants;
    detail = struct('success', logical(result.success), 'solver', options.opf.ac.solver, ...
        'objective', result.f);
    if isfield(result, 'raw') && isfield(result.raw, 'info')
        detail.exit_code = result.raw.info;
    end
    if isfield(result, 'raw') && isfield(result.raw, 'output')
        for field = {'iterations', 'message', 'alg'}
            key = field{1};
            if isfield(result.raw.output, key)
                detail.(key) = result.raw.output.(key);
            end
        end
    end
    loads = isload(network_disp.gen);
    detail.dispatchable_demand_mw = -sum(network_disp.gen(loads, PMIN));
    detail.dispatchable_served_mw = -sum(result.gen(loads, PG));
    detail.dispatchable_shed_mw = detail.dispatchable_demand_mw - detail.dispatchable_served_mw;
    observe(settings, 'recovery_opf_result', island, i, k, parent, detail, result);
end

function detail = vcls_write_detail(network, dispatch, busCol, genBusCol, pminCol, pdCol)
    local = ismember(network.bus(:,busCol), dispatch.gen(dispatch.gen(:,pminCol)<0,genBusCol));
    detail = struct('bus_rows',network.bus_id(local),'prior_pd_mw',network.bus(local,pdCol));
end

function observe_node(settings, network, i, k, node, kind)
    if ~isfield(settings, 'observer')
        return
    end
    [~,~,~,~,~,~,PD] = idx_bus;
    [~,~,~,~,~,~,~,GEN_STATUS] = idx_gen;
    [~,~,~,~,~,~,~,~,~,~,BR_STATUS] = idx_brch;
    detail = struct('type',kind,'load_mw',sum(network.bus(:,PD)), ...
        'generators',nnz(network.gen(:,GEN_STATUS)==1),'lines',nnz(network.branch(:,BR_STATUS)==1));
    if strcmp(kind,'failure')
        detail.load_mw = 0;
        detail.generators = 0;
        detail.lines = 0;
    end
    observe(settings, 'graph_node', network, i, k, node, detail);
end

function observe(settings, stage, network, i, k, parent, detail, dispatch)
    if ~isfield(settings, 'observer')
        return
    end
    entry = struct('stage', stage, 'generation', i, 'local_depth', k, ...
        'graph_parent', parent, 'detail', detail);
    state = struct('bus_rows', network.bus_id, 'gen_rows', network.gen_id, ...
        'branch_rows', network.branch_id);
    if settings.record_states
        state.bus = network.bus;
        state.gen = network.gen;
        state.branch = network.branch;
    end
    if nargin == 8
        % load2disp appends artificial generators in external bus order.
        extra = size(dispatch.gen,1) - numel(network.gen_id);
        state.opf_network = struct('baseMVA', dispatch.baseMVA, 'bus', dispatch.bus, ...
            'gen', dispatch.gen, 'branch', dispatch.branch, 'gencost', dispatch.gencost, ...
            'gen_rows', [network.gen_id; zeros(extra,1)]);
    end
    settings.observer(entry, state);
end
