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

function hpc_session(sessionDir, rootDir, idleMinutes)
% HPC_SESSION  Warm MATLAB session inside a SLURM job (called by adapters/matlab/session.sbatch).
%   hpc_session(sessionDir, rootDir, idleMinutes)
%     sessionDir   session folder on $WORK: inbox/, running/, done/, READY, STOP
%     rootDir      node-local scratch folder; MATLAB must start in rootDir/work
%     idleMinutes  end after this long without a request
%
%   Opens the process pool once, then serves the run requests that hpc.sh drops into
%   <sessionDir>/inbox, until none arrives for idleMinutes or a STOP file appears. A request names
%   the run's job folder (jobdir=...); the run itself is described by <jobdir>/request.txt. Results
%   go to <jobdir> in the same layout as a batch job, with STATUS written last.
%
%   Not meant to be called by hand: use `hpc/hpc.sh session ...` (see the hpc-connector README).
%
%   Each run gets a clean state, so its result matches a fresh batch job: models closed,
%   functions and base workspaces cleared on client and workers, and the work folder replaced
%   by the run's own snapshot. Only the pool itself and the on-disk Simulink cache (slprj/,
%   *.slxc in the work folder) carry over between runs.
    workDir = fullfile(rootDir, 'work');
    numWorkers = str2double(getenv('SLURM_CPUS_PER_TASK'));
    if isnan(numWorkers)
        numWorkers = feature('numcores');
    end
    % Job storage outside the work folder, which is wiped for every run.
    jobStorage = fullfile(rootDir, 'matlab_jobs');
    mkdir(jobStorage);
    cluster = parcluster('Processes');
    cluster.NumWorkers = numWorkers;
    cluster.JobStorageLocation = jobStorage;
    pool = parpool(cluster, numWorkers, 'IdleTimeout', Inf);
    poolCleanup = onCleanup(@() delete(gcp('nocreate')));   % the pool may have been replaced below

    writeText(fullfile(sessionDir, 'READY'), hostName());
    fprintf('[%s] [session] ready, %d workers\n', datetime('now'), numWorkers);

    lastActivity = tic;
    while toc(lastActivity) < idleMinutes*60 && ~isfile(fullfile(sessionDir, 'STOP'))
        requests = dir(fullfile(sessionDir, 'inbox', '*.req'));
        if isempty(requests)
            pause(2);
            continue;
        end
        [~, order] = sort({requests.name});   % tags start with a timestamp: oldest first
        reqName = requests(order(1)).name;
        reqFile = fullfile(sessionDir, 'running', reqName);
        movefile(fullfile(sessionDir, 'inbox', reqName), reqFile);
        if ~isvalid(pool)   % a run (or a crashed worker) deleted the pool: later runs need a fresh one
            fprintf('[%s] [session] pool gone, restarting it\n', datetime('now'));
            delete(gcp('nocreate'));
            pool = parpool(cluster, numWorkers, 'IdleTimeout', Inf);
        end
        queued = readKeyValues(reqFile);
        runRequest(queued.jobdir, readKeyValues(fullfile(queued.jobdir, 'request.txt')), pool, workDir);
        movefile(reqFile, fullfile(sessionDir, 'done', reqName));
        lastActivity = tic;
    end
    fprintf('[%s] [session] stopping (idle or STOP)\n', datetime('now'));
end

function runRequest(jobDir, req, pool, workDir)
    started = datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ssXXX', 'TimeZone', 'local');
    outputs = split(string(strtrim(field(req, 'HPC_OUTPUT_DIRS'))));
    outputs = outputs(outputs ~= "");
    diary(fullfile(jobDir, 'run.log'));
    fprintf('[%s] [session] run %s, %s %s\n', datetime('now'), jobDir, ...
        field(req, 'HPC_TARGET_KIND'), field(req, 'HPC_TARGET'));
    rc = 1;
    try
        resetState(pool);
        replaceWorkFolder(workDir, fullfile(jobDir, 'src'), outputs);
        cd(workDir);
        if strcmp(field(req, 'HPC_TARGET_KIND'), 'script')
            % run(file) would leave the current folder in the script's folder, while project code
            % may assume the repository root; so call the script by name from the base workspace.
            setup = field(req, 'MATLAB_SETUP');
            if ~isempty(setup)
                evalin('base', setup);
            end
            [scriptDir, scriptName] = fileparts(fullfile(workDir, field(req, 'HPC_TARGET')));
            addpath(scriptDir);
            evalin('base', scriptName);
        else
            evalin('base', field(req, 'HPC_MATLAB_CALL'));
        end
        rc = 0;
    catch ME
        fprintf(2, '%s\n', getReport(ME));
    end
    state = 'FAILED';
    if rc == 0
        state = 'COMPLETED';
    end
    fprintf('[%s] [session] %s (exit %d)\n', datetime('now'), state, rc);
    diary('off');

    outDir = fullfile(jobDir, 'out');
    try
        mkdir(outDir);
        for d = outputs'
            if isfolder(fullfile(workDir, d))
                copyfile(fullfile(workDir, d), fullfile(outDir, d));
            end
        end
        writeText(fullfile(outDir, 'matlab_ver.txt'), evalc('ver'));
    catch ME   % a failed copy fails this run, not the session
        fprintf(2, 'copying results failed: %s\n', ME.message);
        rc = 1;
        state = 'FAILED';
    end
    ended = datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ssXXX', 'TimeZone', 'local');
    info = struct('jobid', getenv('SLURM_JOB_ID'), 'node', hostName(), ...
        'cpus', getenv('SLURM_CPUS_PER_TASK'), 'adapter', 'matlab', ...
        'target', field(req, 'HPC_TARGET'), 'call', field(req, 'HPC_MATLAB_CALL'), ...
        'session', true, 'started', char(started), 'ended', char(ended), ...
        'exit_code', rc, 'state', state);
    writeText(fullfile(jobDir, 'job.json'), jsonencode(info, 'PrettyPrint', true));
    % STATUS last: the client treats its appearance as "run finished, results complete".
    writeText(fullfile(jobDir, 'STATUS'), sprintf('%s %d\n', state, rc));
end

function resetState(pool)
    bdclose('all');
    evalin('base', 'clear');
    clear('functions');   %#ok<CLFUNC> intended: a run must not see the previous run's code
    wait(parfevalOnAll(pool, @bdclose, 0, 'all'));
    wait(parfevalOnAll(pool, @evalin, 0, 'base', 'clear'));
    wait(parfevalOnAll(pool, @clear, 0, 'functions'));
end

function replaceWorkFolder(workDir, srcDir, outputs)
    % Keep only the Simulink cache; everything else comes from the run's snapshot.
    entries = dir(workDir);
    for e = entries'
        if any(strcmp(e.name, {'.', '..', 'slprj'})) || endsWith(e.name, '.slxc')
            continue;
        end
        target = fullfile(workDir, e.name);
        if e.isdir
            rmdir(target, 's');
        else
            delete(target);
        end
    end
    copyfile(fullfile(srcDir, '*'), workDir);
    for d = outputs'
        if ~isfolder(fullfile(workDir, d))
            mkdir(fullfile(workDir, d));
        end
    end
    rehash;
    wait(parfevalOnAll(gcp, @rehash, 0));
end

function s = readKeyValues(file)
    s = struct();
    lines = splitlines(strtrim(fileread(file)));
    for i = 1:numel(lines)
        kv = split(lines{i}, '=');
        if numel(kv) >= 2 && isvarname(kv{1})
            s.(kv{1}) = strjoin(kv(2:end), '=');
        end
    end
end

function v = field(s, name)
    v = '';
    if isfield(s, name)
        v = s.(name);
    end
end

function name = hostName()
    [~, name] = system('hostname');   % HOSTNAME is a bash variable, not in MATLAB's environment
    name = strtrim(name);
end

function writeText(file, text)
    fid = fopen(file, 'w');
    fprintf(fid, '%s', text);
    fclose(fid);
end
