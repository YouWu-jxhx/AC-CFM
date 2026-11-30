function research_validation(output)
% Guard the audit findings at the simulation, action and output boundaries.
    cfg = accfmlab.config();
    accfmlab.setup();
    define_constants;
    assert(isequal(accfm_bounded_dispatch([5;50],[10;0],[30;80],55),[10;45]));
    assert(isequal(accfm_bounded_dispatch([10;0],[0;0],[10;15],20),[10;10]));
    assert(isequal(accfm_bounded_dispatch([5;8],[10;10],[10;10],5),[10;10]));

    cfg.record_states = true;
    cfg.protection_model = 'upstream';
    cfg.fault = accfmlab.fault([33 71]);
    cfg.output_dir = fullfile(output,'terminal-limit');
    result = accfmlab.run(cfg);
    assert(result.summary.status=="completed_model" && strcmp(result.terminal_audit.status,'infeasible'));
    assert(any([result.terminal_audit.islands.voltage_excess_pu]>0.01));
    assert_applied_trips(result,BR_STATUS);

    cfg.protection_model = 'research';
    cfg.fault = accfmlab.fault(9);
    cfg.output_dir = fullfile(output,'research-model');
    result = accfmlab.run(cfg);
    assert(result.summary.status=="completed_model" || result.summary.status=="model_opf_trip");
    assert(isfinite(result.summary.lost_mw) && abs(result.ledger.closure_mw)<1e-6);
    assert_applied_trips(result,BR_STATUS);

    stock = loadcase(cfg.case_file);
    cfg.fault = accfmlab.fault([],[],stock.bus(:,BUS_I));
    cfg.output_dir = fullfile(output,'all-demand-removed');
    result = accfmlab.run(cfg);
    assert(result.summary.status=="completed_model" && result.summary.ls_total==1);
    assert(abs(result.summary.initial_bus_lost_mw - sum(stock.bus(:,PD)))<1e-6);
    assert(strcmp(result.terminal_audit.status,'deenergized'));
    fprintf('ACCFMLAB_RESEARCH_VALIDATION_PASSED %s\n',output);
end

function assert_applied_trips(record,statusCol)
    journal = record.events;
    actions = find(cellfun(@(e) strcmp(e.stage,'action_applied') && strcmp(e.detail.type,'OL'),journal));
    assert(~isempty(actions));
    for index = actions.'
        early = journal{index};
        prior = journal{index-1};
        [found,local] = ismember(early.detail.branch_rows,prior.branch_rows);
        assert(all(found) && all(record.states{index-1}.branch(local,statusCol)==1));
        [found,local] = ismember(early.detail.branch_rows,early.branch_rows);
        assert(all(found) && all(record.states{index}.branch(local,statusCol)==0));
    end
end
