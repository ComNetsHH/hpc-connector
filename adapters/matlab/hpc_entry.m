% hpc-connector: runs a project's code on the TUHH HPC cluster (SLURM)
% and copies the results back
% Copyright (C) 2026  Institute of Communication Networks (ComNets),
%                     Hamburg University of Technology (TUHH)
%           (C) 2026  Daniel Plöger
%
% This program is free software: you can redistribute it and/or modify
% it under the terms of the GNU General Public License as published by
% the Free Software Foundation, either version 3 of the License, or
% (at your option) any later version.
%
% This program is distributed in the hope that it will be useful,
% but WITHOUT ANY WARRANTY; without even the implied warranty of
% MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
% GNU General Public License for more details.
%
% You should have received a copy of the GNU General Public License
% along with this program.  If not, see <https://www.gnu.org/licenses/>.

function hpc_entry()
% HPC_ENTRY  Run one MATLAB target inside a SLURM batch job (called by adapters/matlab/job.sh).
%   Reads the run from the environment, as set by hpc-connector:
%     HPC_TARGET_KIND   "name": evaluate HPC_MATLAB_CALL in the base workspace
%                       "script": run the repo-relative script HPC_TARGET after MATLAB_SETUP
%     MATLAB_POOL       "yes": open a process pool with one worker per allocated core first
%
%   Runs in the job's copy of the project (the current folder). Writes matlab_ver.txt there.
%   Not meant to be called by hand: use the project's hpc/hpc.sh (see the hpc-connector README).
    writeText('matlab_ver.txt', evalc('ver'));

    if strcmpi(getenv('MATLAB_POOL'), 'yes')
        numWorkers = str2double(getenv('SLURM_CPUS_PER_TASK'));
        if isnan(numWorkers)
            numWorkers = feature('numcores');
        end
        % Job storage under the run folder: the default lives in prefdir, and parallel jobs on the
        % same node must not share it.
        jobStorage = fullfile(pwd, 'tmp', 'matlab_jobs');
        mkdir(jobStorage);
        cluster = parcluster('Processes');
        cluster.NumWorkers = numWorkers;
        cluster.JobStorageLocation = jobStorage;
        pool = parpool(cluster, numWorkers);
        poolCleanup = onCleanup(@() delete(pool));
    end

    if strcmp(getenv('HPC_TARGET_KIND'), 'script')
        runScript(pwd, getenv('HPC_TARGET'), getenv('MATLAB_SETUP'));
    else
        evalin('base', getenv('HPC_MATLAB_CALL'));
    end
end

function runScript(rootDir, script, setup)
    % run(file) would leave the current folder in the script's folder, while project code may
    % assume the repository root; so call the script by name from the base workspace.
    cd(rootDir);
    if ~isempty(setup)
        evalin('base', setup);
    end
    [scriptDir, scriptName] = fileparts(fullfile(rootDir, script));
    addpath(scriptDir);
    evalin('base', scriptName);
end

function writeText(file, text)
    fid = fopen(file, 'w');
    fprintf(fid, '%s', text);
    fclose(fid);
end
