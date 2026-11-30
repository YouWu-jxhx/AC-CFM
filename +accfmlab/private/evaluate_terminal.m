function audit = evaluate_terminal(result)
% Evaluate exported electrical values without another solver call.
    define_constants;
    bus = result.bus;
    gen = result.gen;
    branch = result.branch;
    activeBus = bus(:,BUS_TYPE) ~= NONE;
    activeGen = gen(:,GEN_STATUS) > 0;
    activeBranch = branch(:,BR_STATUS) > 0;
    available = bus(activeBus,BUS_I);
    topologyOK = all(ismember(gen(activeGen,GEN_BUS),available)) && ...
        all(ismember(branch(activeBranch,[F_BUS T_BUS]),available),'all');
    audit = struct('status','unassessed','energized_buses',nnz(activeBus), ...
        'island_count',0,'islands',[],'topology_ok',topologyOK);
    if ~topologyOK
        audit.status = 'infeasible';
        return
    end
    if isempty(available)
        audit.status = 'deenergized';
        return
    end

    caseData = struct('version','2','baseMVA',result.baseMVA, ...
        'bus',bus,'gen',gen,'branch',branch);
    internal = ext2int(caseData);
    [groups,isolated] = find_islands(internal);
    components = [groups(:); num2cell(isolated(:))];
    audit.island_count = numel(components);
    [y,yf,yt] = makeYbus(internal);
    v = internal.bus(:,VM).*exp(1i*pi/180*internal.bus(:,VA));
    mismatch = abs(v.*conj(y*v) - makeSbus(internal.baseMVA,internal.bus,internal.gen));
    lines = internal.branch;
    actualF = complex(lines(:,PF),lines(:,QF));
    actualT = complex(lines(:,PT),lines(:,QT));
    computedF = internal.baseMVA*v(lines(:,F_BUS)).*conj(yf*v);
    computedT = internal.baseMVA*v(lines(:,T_BUS)).*conj(yt*v);
    byIsland = cell(numel(components),1);
    for n = 1:numel(components)
        nodes = components{n};
        g = internal.gen(ismember(internal.gen(:,GEN_BUS),nodes),:);
        l = ismember(lines(:,F_BUS),nodes);
        b = internal.bus(nodes,:);
        rating = lines(l,RATE_A);
        angle = internal.bus(lines(l,F_BUS),VA)-internal.bus(lines(l,T_BUS),VA);
        lower = lines(l,ANGMIN);
        upper = lines(l,ANGMAX);
        useLower = lower > -360 & (lower ~= 0 | upper ~= 0);
        useUpper = upper < 360 & (lower ~= 0 | upper ~= 0);
        ends = max(abs(computedF(l)),abs(computedT(l)));
        limits = [worst(b(:,VMIN)-b(:,VM),b(:,VM)-b(:,VMAX)), ...
            worst(g(:,PMIN)-g(:,PG),g(:,PG)-g(:,PMAX)), ...
            worst(g(:,QMIN)-g(:,QG),g(:,QG)-g(:,QMAX)), ...
            worst(ends(rating>0)-rating(rating>0)), ...
            worst(lower(useLower)-angle(useLower),angle(useUpper)-upper(useUpper))];
        residual = worst(mismatch(nodes));
        flowError = worst(abs(actualF(l)-computedF(l)),abs(actualT(l)-computedT(l)));
        references = nnz(b(:,BUS_TYPE)==REF);
        finiteState = all(isfinite(b(:,[VM VA PD QD GS BS])),'all') && ...
            all(b(:,VM)>0) && all(isfinite(g(:,[PG QG])),'all') && ...
            all(isfinite([residual,flowError,limits]));
        status = 'unassessed';
        if finiteState
            status = 'feasible';
            if references~=1 || residual>1e-6 || flowError>1e-3 || ...
                    any(limits>[1e-5 1e-3 1e-3 1e-3 1e-4])
                status = 'infeasible';
            end
        end
        byIsland{n} = struct('bus_numbers',internal.order.bus.i2e(nodes), ...
            'status',status,'reference_count',references,'balance_residual_pu',residual, ...
            'branch_flow_error_mva',flowError,'voltage_excess_pu',limits(1), ...
            'generator_p_excess_mw',limits(2),'generator_q_excess_mvar',limits(3), ...
            'thermal_excess_mva',limits(4),'angle_excess_deg',limits(5));
    end
    audit.islands = vertcat(byIsland{:});
    outcomes = {audit.islands.status};
    if any(strcmp(outcomes,'infeasible'))
        audit.status = 'infeasible';
    elseif all(strcmp(outcomes,'feasible'))
        audit.status = 'feasible';
    end
end

function value = worst(varargin)
    values = vertcat(0,varargin{:});
    if any(isnan(values))
        value = NaN;
    else
        value = max(values);
    end
end
