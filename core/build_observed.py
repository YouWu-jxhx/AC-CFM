"""Generate the instrumented AC-CFM core and its versioned protection rules."""

import argparse
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "vendor/AC-CFM"
LOCK = ROOT / "core/vendor-lock.json"
OBSERVED = ROOT / "core/accfm_observed.m"


def verified_source(vendor, lock):
    entries = lock["files"]
    expected = {entry["path"]: entry["sha256"] for entry in entries}
    paths = {path.relative_to(vendor).as_posix(): path
             for path in vendor.rglob("*") if path.is_file()}
    if len(entries) != len(expected) or expected.keys() != paths.keys():
        raise ValueError("Vendor file inventory differs from core/vendor-lock.json")
    original = None
    for name, path in paths.items():
        content = path.read_bytes()
        if hashlib.sha256(content).hexdigest() != expected[name]:
            raise ValueError(f"Vendor SHA-256 mismatch for {name}")
        if name == "accfm.m":
            original = content.decode("utf-8").replace("\r\n", "\n").replace("\r", "\n")
    if original is None:
        raise ValueError("Missing original accfm.m")
    return original


def build_source(source):
    def replace(old, new):
        nonlocal source
        if source.count(old) != 1:
            raise ValueError(f"Expected one upstream match for {old!r}")
        source = source.replace(old, new, 1)


    def before(anchor, code):
        replace(anchor, code + "\n" + anchor)


    def after(anchor, code):
        replace(anchor, anchor + "\n" + code)


    def observe(stage, network="network", detail="struct()", parent="Gnode_parent"):
        return f"observe(settings, '{stage}', {network}, i, k, {parent}, {detail});"


    replace("= accfm(network, initial_contingency, settings)", "= accfm_observed(network, initial_contingency, settings)")
    before("    % disable MATLAB warnings", "    observe(settings, 'after_initial', network, 0, 0, 'event', initial_contingency);")
    before("    % error if iteration limit reached", "    " + observe("island_enter"))
    before("            % apply recursion to every island", "            " + observe("island_split", "island", "struct('source', Gnode_parent)", "Gnode_name"))
    before("            network = trip_nodes(network, network.bus(:, BUS_I));\n            network.bus_tripped(:, i) = 1;\n            \n            if settings.verbose",
           "            " + observe("island_without_supply", detail=(
               "struct('load_mw', sum(network.bus(:, PD)), "
               "'no_active_capacity', ~any(network.gen(:, PMAX) > 0 & network.gen(:, GEN_STATUS) == 1), "
               "'no_grid_forming', ~isempty(settings.grid_forming) && isfield(network, 'gentype') && "
               "~any(ismember(network.gentype(network.gen(:, GEN_STATUS) == 1), settings.grid_forming)))")))
    before("                [network, Gnode_parent] = apply_vcls(network, settings, Gnode_parent, i, k);\n                conditions_changed = 1;",
           "                " + observe("missing_reference"))
    replace("network = distribute_slack(network, network_prev, settings);",
            "network = distribute_slack(network, network_prev, settings, i, k, Gnode_parent);")
    replace("function network = distribute_slack(network, network_prev, settings)",
            "function network = distribute_slack(network, network_prev, settings, i, k, Gnode_parent)")
    replace("                catch\n                    % sometimes", "                catch err\n                    " +
            observe("pf_exception", detail="struct('identifier', err.identifier, 'message', err.message)") +
            "\n                    % sometimes")
    before("                    [network, Gnode_parent] = apply_vcls(network, settings, Gnode_parent, i, k);",
           "                    " + observe("pf_recovery_required"))
    after("                sum_gmax = sum(network.gen(gens, PMAX));",
          "                " + observe("before_frequency", detail="struct('delta_pg_mw', dG, 'load_mw', sum_d, 'pg_mw', sum_g, 'pmax_mw', sum_gmax)"))
    before("                %% O/UXL", "                " + observe("before_limit_actions", detail=(
        "struct('branch_rows', network.branch_id(exceeded_lines), 'bus_rows', network.bus_id(exceeded_buses), "
        "'low_p_gen_rows', network.gen_id(exceeded_gens_p), 'xl_gen_rows', network.gen_id(exceeded_gens_q))")))
    before("            % cascade continues", "            " + observe("after_actions", detail="struct('load_mw', sum(network.bus(:, PD)))"))
    after("                    network.G.Nodes.Type(findnode(network.G, Gnode_parent)) = {'success'};",
          "                    " + observe("graph_success"))
    replace("            network.bus_tripped(:, i) = 1;\n            \n            if settings.verbose",
            "            network.bus_tripped(:, i) = 1;\n            " +
            observe("island_deenergized") + "\n\n            if settings.verbose")

    # Record each original graph edge at creation, so it keeps the model's
    # processing order and its island scope, including parallel edges.
    details = {
        "UFLS": "'bus_rows', ufls_bus_rows, 'load_before_mw', sum_d, 'fraction', 1-ls_factor",
        "OFGS": "'gen_rows', network.gen_id(ind(1:gens_to_shed))",
        "XL": "'gen_rows', network.gen_id(exceeded_gens_q), 'load_before_mw', xl_load_before",
        "ULGT": "'gen_rows', network.gen_id(exceeded_gens_p)",
        "UVLS": ("'bus_rows', network.bus_id([buses_uvls_apply(:); buses_uvls_exceeded(:)]), "
                 "'stepped_bus_rows', network.bus_id(buses_uvls_apply), 'load_before_mw', load_initial"),
        "OL": "'branch_rows', network.branch_id(exceeded_lines)",
        "SH": "'bus_rows', shunt_bus_rows",
        "VC": "'bus_rows', network.bus_id(ismember(network.bus(:, BUS_I), shed_bus_numbers)), 'load_before_mw', load_initial",
        "OPF": "'bus_rows', network.bus_id, 'reason', opf_trip_reason, 'load_before_mw', load_initial",
    }
    before("        network = trip_nodes(network, network.bus(:, BUS_I));\n        network.bus_tripped(:, i) = 1;",
           "        opf_trip_reason = 'recovery_attempts_exhausted';")
    before("            network = trip_nodes(network, network.bus(:, BUS_I));\n            network.bus_tripped(:, i) = 1;\n\n            Gnode_name",
           "            opf_trip_reason = 'verification_pf_failed';")
    before("            shunt_devices = length(find(network.bus(:, BS)));", "            shunt_bus_rows = network.bus_id(network.bus(:, BS) ~= 0);")
    before("                        network.bus(:, [PD QD]) = ls_factor * network.bus(:, [PD QD]);\n                        network.bus_ufls(:, i)",
           "                        ufls_bus_rows = network.bus_id(any(network.bus(:, [PD QD]) ~= 0, 2));")
    before("                    % O/UXL", "                    xl_load_before = sum(network.bus(:, PD));")
    before("            network.bus_uvls(ismember(network.bus(:, BUS_I), results_disp.gen",
           "            " + observe("vcls_write", detail=(
               "vcls_write_detail(network, results_disp, BUS_I, GEN_BUS, PMIN, PD)")))
    before("        results_disp.gen(results_disp.gen(:, PMIN) < 0, :) = [];", """        shed_bus_numbers = [];
        if ~isempty(loads_shed)
            dispatchable = results_disp.gen(:, PMIN) < 0;
            changed = dispatchable & (abs(results_disp.gen(:, PG) - results_disp.gen(:, PMIN)) > 1e-6);
            shed_bus_numbers = results_disp.gen(changed, GEN_BUS);
        end""")
    expected_actions = dict.fromkeys(details, 1)
    expected_actions["OPF"] = 2
    seen_actions = dict.fromkeys(details, 0)
    pf_calls = 0
    node_calls = 0
    output = []
    for line in source.splitlines():
        if " = runpf(network, settings.mpopt);" in line:
            pf_calls += 1
            lhs = line.split("=")[0].strip()
            label = "verification_pf" if lhs == "result" else "ac_pf"
            line = line.replace("runpf(network, settings.mpopt)", f"observed_pf(network, settings, i, k, Gnode_parent, '{label}')")
        output.append(line)
        if " = addnode(" in line:
            node_calls += 1
            indent = " " * (len(line) - len(line.lstrip()))
            if "size(island.bus" in line:
                net, node, generation, depth, kind = "island", "Gnode_name", "i", "k", "''"
            elif "size(network.bus" in line and "{'root'}" in line:
                net, node, generation, depth, kind = "network", "'root'", "0", "0", "'root'"
            elif "size(network.bus" in line and "{'event'}" in line:
                net, node, generation, depth, kind = "network", "'event'", "0", "0", "'event'"
            else:
                net, node, generation, depth = "network", "Gnode_name", "i", "k"
                kind = "'failure'" if "{'failure'}" in line else "''"
            output.append(indent + f"observe_node(settings, {net}, {generation}, {depth}, {node}, {kind});")
        for action, ids in details.items():
            if "addedge(" in line and "{'" + action + "'}" in line:
                seen_actions[action] += 1
                output.append(" " * (len(line) - len(line.lstrip())) + observe(
                    "action", detail=(f"struct('type', '{action}', 'target', Gnode_name, {ids}, "
                                      "'load_after_mw', sum(network.bus(:, PD)))")))
    if pf_calls != 6 or node_calls != 13 or seen_actions != expected_actions:
        raise ValueError(f"Unexpected instrumentation counts: {pf_calls} PF calls, {node_calls} nodes, {seen_actions}")
    source = "\n".join(output) + "\n"

    # Record the write before any diagram bookkeeping or secondary PF.
    # The later action entry still describes the native graph edge.
    for action, write, indent in (
        ("UFLS", "network.bus_ufls(:, i) = 1 - ls_factor;", 24),
        ("OFGS", "network.gen_tripped(ind(1:gens_to_shed), i) = 1;", 24),
        ("ULGT", "network.gen_tripped(exceeded_gens_p, i) = 1;", 20),
        ("OL", "network.branch_tripped(exceeded_lines, i) = 1;", 20),
    ):
        after(write, " " * indent + observe(
            "action_applied", detail=(f"struct('type', '{action}', {details[action]}, "
                                      "'load_after_mw', sum(network.bus(:, PD)))")))

    # Keep the physical upstream path explicitly selectable for published baselines.
    after("    network.load = zeros(settings.max_recursion_depth, 1);",
          "    network.uvls_steps = zeros(size(network.bus, 1), 1);")
    replace("'bus_ufls'};", "'bus_ufls', 'uvls_steps'};")
    after("            network.bus_ufls(ismember(network.bus_id, island.bus_id), :) = island.bus_ufls;",
          "            network.uvls_steps(ismember(network.bus_id, island.bus_id)) = island.uvls_steps;")
    replace("    if i + k > settings.max_recursion_depth",
            "    if i > settings.max_recursion_depth || (~research_rules(settings) && i+k > settings.max_recursion_depth)")
    first = source.index("    result_cascade.ls_total =")
    last = source.index("    result_cascade.elapsed =", first)
    shares = source[first:last].rstrip()
    replace(shares, """    if research_rules(settings) && load_initial == 0
        result_cascade.ls_total = 0;
        result_cascade.ls_ufls = 0;
        result_cascade.ls_uvls = 0;
        result_cascade.ls_vcls = 0;
        result_cascade.ls_opf = 0;
        result_cascade.ls_tripped = 0;
    else
""" + "\n".join("    " + line for line in shares.splitlines()) + "\n    end")
    replace("|| sum(network.bus(:, PD)) == 0",
            "|| ~has_demand(network, settings, PD, QD)")
    replace("            if sum(network.bus(:, PD)) > 0 && (conditions_changed",
            "            if has_demand(network, settings, PD, QD) && (conditions_changed")
    replace("'load_mw', sum(network.bus(:, PD)), 'no_active_capacity'",
            "'load_mw', sum(network.bus(:, PD)), 'no_demand', ~has_demand(network, settings, PD, QD), 'no_active_capacity'")

    # Research UFLS uses the measured island losses as a lower bound on consumption.
    before("                        ufls_bus_rows = network.bus_id",
           """                        if research_rules(settings)
                            ls_factor = max(0, min(1, sum_gtarget / max(sum_g, (1 + settings.P_overhead) * sum_d)));
                        end
                        if ~research_rules(settings) || ls_factor < 1""")
    start = source.index("                        ufls_bus_rows = network.bus_id")
    end = source.index("                        Gnode_parent = Gnode_name;", start) + len("                        Gnode_parent = Gnode_name;")
    body = source[start:end]
    replace(body, "\n".join("    " + line if line.strip() else line for line in body.splitlines()) +
            "\n                        end")
    replace("                        [~, ind] = sort(network.gen(:, PMAX) ./ network.gen(:, GEN_STATUS));",
            """                        if research_rules(settings)
                            [~, ranks] = sort(network.gen(gens, PMAX));
                            ind = gens(ranks);
                        else
                            [~, ind] = sort(network.gen(:, PMAX) ./ network.gen(:, GEN_STATUS));
                        end""")
    before("                        network.G = addedge(network.G, table({Gnode_parent Gnode_name}, {'OFGS'}",
           """                        ofgs_weight = length(gens_to_shed);
                        if research_rules(settings)
                            ofgs_weight = gens_to_shed;
                        end""")
    replace("{'OFGS'}, length(gens_to_shed),", "{'OFGS'}, ofgs_weight,")

    before("                observe(settings, 'before_limit_actions'",
           """                if research_rules(settings)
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
                end""")
    start = source.index("                        ls_factor = sum(network.gen(gens, QMAX))")
    end = source.index("                        network.bus(:, [PD QD]) = ls_factor", start)
    body = source[start:end].rstrip()
    replace(body, """                        if research_rules(settings)
                            ls_factor = xl_retained;
                        else
""" + "\n".join("    " + line if line.strip() else line for line in body.splitlines()) +
            "\n                        end")
    after("                    uvls_steps_applied = sum(network.bus_uvls ~= 0, 2);",
          """                    if research_rules(settings)
                        uvls_steps_applied = network.uvls_steps;
                    end""")
    before("                    % trip buses with exceeded uvls steps",
           """                    step_counts = sum(network.bus_uvls ~= 0, 2);
                    if research_rules(settings)
                        network.uvls_steps(buses_uvls_apply) = network.uvls_steps(buses_uvls_apply) + 1;
                        step_counts = network.uvls_steps;
                    end""")
    replace("setdiff(find(sum(network.bus_uvls ~= 0, 2) >= settings.uvls_max_steps)",
            "setdiff(find(step_counts >= settings.uvls_max_steps)")
    after("    slack_gen = get_slack_gen(network);\n    \n    % determine the change in slack generation since previous generation",
          """    if research_rules(settings)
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
    end""")

    replace("results_disp = runopf(network_disp, mpoption(settings.mpopt, 'opf.ac.solver', 'IPOPT'));",
            "results_disp = observed_opf(network_disp, mpoption(settings.mpopt, 'opf.ac.solver', 'IPOPT'), settings, network, i, k, Gnode_parent);")
    replace("results_disp = runopf(network_disp, settings.mpopt);",
            "results_disp = observed_opf(network_disp, settings.mpopt, settings, network, i, k, Gnode_parent);")

    before("            % cascade continues", """            intervention_applied = false;
            if network.success && has_demand(network, settings, PD, QD)
                [network, Gnode_parent, intervention_applied] = controlled_opening(network, settings, i, k, Gnode_parent);
            end""")
    replace("            if has_demand(network, settings, PD, QD) && (conditions_changed",
            "            if intervention_applied || has_demand(network, settings, PD, QD) && (conditions_changed")

    source += """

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
"""
    return source


def update_observed(target, expected, *, check):
    if check:
        if not target.is_file() or target.read_bytes() != expected:
            raise ValueError("Observer differs from generated output. Run python core/build_observed.py")
    else:
        target.write_bytes(expected)


def main():
    lock = json.loads(LOCK.read_text(encoding="utf-8"))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Validate without writing the observer")
    parser.add_argument("--version", action="version", version=lock["generator_version"])
    args = parser.parse_args()
    try:
        source = verified_source(VENDOR, lock)
        update_observed(OBSERVED, build_source(source).encode("utf-8"), check=args.check)
    except (OSError, ValueError) as err:
        parser.exit(1, f"{err}\n")
    if args.check:
        print("Vendor and generated observer match")


if __name__ == "__main__":
    main()
