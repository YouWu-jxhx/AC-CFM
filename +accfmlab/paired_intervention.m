function manifest = paired_intervention(fault, branchRow, generation, seed)
% Produce a matched control and branch opening after a native protection round.
    arguments
        fault (1,1) struct
        branchRow (1,1) double {mustBeInteger,mustBePositive,mustBeFinite}
        generation (1,1) double {mustBeInteger,mustBePositive,mustBeFinite}
        seed (1,1) double {mustBeInteger,mustBeNonnegative,mustBeFinite} = 118001
    end
    manifest = repmat(accfmlab.scenarios(fault, seed), 1, 2);
    manifest(2).id = 2;
    manifest(1).intervention = struct('branch_row',branchRow, ...
        'generation',generation,'mode','control');
    manifest(2).intervention = manifest(1).intervention;
    manifest(2).intervention.mode = 'open';
end
