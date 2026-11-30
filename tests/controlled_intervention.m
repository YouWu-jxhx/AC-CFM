function controlled_intervention(output)
% Exercise a delayed opening that islands a leaf with a known demand.
    accfmlab.setup();
    define_constants;
    mkdir(output);
    mpc = loadcase('case9');
    mpc.bus(end+1,:) = mpc.bus(5,:);
    mpc.bus(end,[BUS_I PD QD GS BS]) = [10 3 1 0 0];
    mpc.branch(:,[RATE_A RATE_B RATE_C]) = 500;
    mpc.branch(end+1,:) = mpc.branch(2,:);
    mpc.branch(end,[BR_R BR_X BR_B]) = [1 10 0];
    mpc.branch(end+1,:) = mpc.branch(2,:);
    mpc.branch(end,[F_BUS T_BUS BR_R BR_X BR_B]) = [5 10 .005 .03 0];
    path = fullfile(output,'leaf-load.mat');
    save(path,'mpc');

    cfg = accfmlab.config();
    cfg.case_file = path;
    cfg.operating_point = 'pf';
    cfg.record_states = true;
    cfg.output_dir = fullfile(output,'paired');
    fault = accfmlab.fault(10);
    manifest = accfmlab.paired_intervention(fault,11,1);
    summary = accfmlab.batch(cfg,manifest);
    assert(isequal(summary.intervention_status,["checkpoint_reached";"applied"]));
    assert(all(summary.terminal_status=="feasible") && ~any(summary.has_solver_failure));
    assert(isequal(summary.n_ol,[0;0]) && isequal(summary.n_secondary,[0;1]));
    assert(max(abs(summary.lost_mw-[0;3]))<1e-8);
    a = load(fullfile(cfg.output_dir,'scenario_000001','record.mat'),'record');
    b = load(fullfile(cfg.output_dir,'scenario_000002','record.mat'),'record');
    cutoff = find(cellfun(@(e) strcmp(e.stage,'intervention_checkpoint'),a.record.events));
    assert(isscalar(cutoff) && cutoff<numel(b.record.events));
    assert(isequaln(a.record.events(1:cutoff), b.record.events(1:cutoff)));
    assert(isequaln(a.record.states(1:cutoff), b.record.states(1:cutoff)));
    assert(b.record.states{cutoff}.branch(11,BR_STATUS)==1 && ...
        b.record.states{cutoff+1}.branch(11,BR_STATUS)==0);
    assert(isequal(b.record.ledger.branch.controlled_rows,11));
    assert(isempty(b.record.ledger.branch.explicit_trip_rows));

    cfg.output_dir = fullfile(output,'unreached');
    summary = accfmlab.batch(cfg,accfmlab.paired_intervention(fault,11,2));
    assert(all(summary.intervention_status=="not_reached") && all(summary.lost_mw==0));
    cfg.output_dir = fullfile(output,'offline');
    summary = accfmlab.batch(cfg,accfmlab.paired_intervention(fault,10,1));
    assert(all(summary.intervention_status=="invalid_input") && all(summary.status=="error"));
    fprintf('ACCFMLAB_CONTROLLED_INTERVENTION_PASSED %s\n',output);
end
