    // ===== Upload =====
    window.toggleUploadZone = function() {
        uploadZoneVisible = !uploadZoneVisible;
        document.getElementById('dropzone').classList.toggle('visible', uploadZoneVisible);
    };

    // The plugin's HTTP server handles a single request at a time, so every
    // upload path funnels through one queue: a second drop landing mid
    // transfer, or loose files racing a folder, would just stall on timeouts.
    var uploadQueue = Promise.resolve();

    function enqueueUpload(task) {
        var next = uploadQueue.then(task);
        // One failure must not poison the queue for later uploads.
        uploadQueue = next.catch(function() {});
        return next;
    }

    // ===== Overall progress =====
    // Totals grow as work is queued and reset once everything has finished.
    var uploadStats = { totalFiles: 0, doneFiles: 0, totalBytes: 0, doneBytes: 0, currentBytes: 0 };
    var overallHideTimer = null;

    function trackQueued(fileCount, byteCount) {
        clearTimeout(overallHideTimer);
        uploadStats.totalFiles += fileCount;
        uploadStats.totalBytes += byteCount;
        renderOverall();
    }

    function trackProgress(loaded) {
        uploadStats.currentBytes = loaded;
        renderOverall();
    }

    function trackDone(size) {
        uploadStats.doneFiles++;
        uploadStats.doneBytes += size || 0;
        uploadStats.currentBytes = 0;
        renderOverall();
        if (uploadStats.doneFiles >= uploadStats.totalFiles) {
            overallHideTimer = setTimeout(function() {
                uploadStats = { totalFiles: 0, doneFiles: 0, totalBytes: 0, doneBytes: 0, currentBytes: 0 };
                renderOverall();
            }, 2500);
        }
    }

    function renderOverall() {
        var el = document.getElementById('uploadOverall');
        if (!el) return;
        var s = uploadStats;
        // A single file already has its own row; the summary helps from two on.
        if (s.totalFiles < 2) {
            el.classList.remove('visible');
            return;
        }
        var fraction = s.totalBytes ? Math.min(1, (s.doneBytes + s.currentBytes) / s.totalBytes) : (s.doneFiles / s.totalFiles);
        var pct = Math.round(fraction * 100);
        el.classList.add('visible');
        document.getElementById('uploadOverallText').textContent =
            t('Uploaded {n} of {m} files').replace('{n}', s.doneFiles).replace('{m}', s.totalFiles) + ' · ' + pct + '%';
        document.getElementById('uploadOverallBar').style.width = pct + '%';
    }

    function sumSizes(files) {
        var total = 0;
        for (var i = 0; i < files.length; i++) total += (files[i].size || 0);
        return total;
    }

    // ===== Failed uploads =====
    // Failed files stay retryable until dismissed (single or all at once).
    var failedUploads = []; // [{file, destPath, error}]

    function addFailedUpload(file, destPath, error) {
        failedUploads.push({ file: file, destPath: destPath, error: error });
        renderFailedUploads();
    }

    function renderFailedUploads() {
        var banner = document.getElementById('failedUploadsBanner');
        if (!banner) return;
        if (failedUploads.length === 0) {
            banner.classList.remove('visible');
            return;
        }
        document.getElementById('failedUploadsTitle').textContent =
            t('{n} uploads failed').replace('{n}', failedUploads.length);
        var html = '';
        for (var i = 0; i < failedUploads.length; i++) {
            var f = failedUploads[i];
            html += '<li><div class="failed-upload-info"><span class="failed-upload-name">' + escapeHtml(f.file.name) + '</span>' +
                '<span class="failed-upload-error">' + escapeHtml(f.error || '') + '</span></div>' +
                '<button class="btn btn-secondary btn-sm" type="button" onclick="retryFailedUpload(' + i + ')">' + escapeHtml(t('Retry')) + '</button></li>';
        }
        document.getElementById('failedUploadsList').innerHTML = html;
        banner.classList.add('visible');
    }

    window.retryFailedUpload = function(index) {
        var item = failedUploads.splice(index, 1)[0];
        renderFailedUploads();
        if (!item) return;
        trackQueued(1, item.file.size || 0);
        enqueueUpload(function() { return uploadFile(item.file, item.destPath, newUploadContext(false)); });
    };

    window.retryAllFailedUploads = function() {
        var items = failedUploads;
        failedUploads = [];
        renderFailedUploads();
        if (items.length === 0) return;
        trackQueued(items.length, sumSizes(items.map(function(i) { return i.file; })));
        enqueueUpload(async function() {
            var ctx = newUploadContext(items.length > 1);
            for (var i = 0; i < items.length; i++) {
                await uploadFile(items[i].file, items[i].destPath, ctx);
            }
        });
    };

    window.dismissFailedUploads = function() {
        failedUploads = [];
        renderFailedUploads();
    };

    // ===== Name conflicts =====
    // Before sending, the destination is listed once so a clash is caught
    // before the bytes go over the air. The server refuses to overwrite on
    // its own (409), so a clash the listing missed is still handled.

    /**
     * Per-run upload context: caches destination listings and remembers an
     * "apply to all" conflict decision. multi: more than one item queued.
     */
    function newUploadContext(multi) {
        var listings = Object.create(null);
        return {
            multi: multi,
            filePolicy: null,
            folderPolicy: null,
            namesFor: async function(destPath) {
                if (listings[destPath]) return listings[destPath];
                var names = Object.create(null);
                try {
                    var params = new URLSearchParams({ path: destPath, hidden: '1' });
                    var data = await api('GET', '/api/files?' + params);
                    for (var i = 0; i < data.entries.length; i++) {
                        // Case-insensitive: FAT storage (most e-readers) is.
                        names[data.entries[i].name.toLowerCase()] = { is_dir: !!data.entries[i].is_dir };
                    }
                } catch (e) {
                    // Missing folder (not created yet): nothing can clash.
                }
                listings[destPath] = names;
                return names;
            }
        };
    }

    // Mirrors the server's iOS Safari fix (".epub.zip" -> ".epub").
    function serverFileName(name) {
        if (/\.epub\.zip$/.test(name) || /\.cbz\.zip$/.test(name)) return name.replace(/\.zip$/, '');
        return name;
    }

    /** First "name (n).ext" that is not taken in names. */
    function freeName(name, names) {
        var compound = name.match(/\.(fb2|epub|cbz)\.zip$/i);
        var dot = name.lastIndexOf('.');
        var base = name, ext = '';
        if (compound) {
            base = name.slice(0, -compound[0].length);
            ext = compound[0];
        } else if (dot > 0) {
            base = name.slice(0, dot);
            ext = name.slice(dot);
        }
        for (var n = 1; n < 10000; n++) {
            var candidate = base + ' (' + n + ')' + ext;
            if (!names[candidate.toLowerCase()]) return candidate;
        }
        return base + ' (' + Date.now() + ')' + ext;
    }

    var conflictResolve = null;

    /**
     * Ask what to do about a name clash. Resolves to 'replace', 'keep' or
     * 'skip'. With "apply to all" ticked, later clashes reuse the answer.
     */
    function askConflict(ctx, name, existingIsDir, isFolder) {
        var policyKey = isFolder ? 'folderPolicy' : 'filePolicy';
        // Replacing is impossible when a file and a folder would collide.
        var canReplace = isFolder ? existingIsDir : !existingIsDir;
        if (ctx[policyKey] && (ctx[policyKey] !== 'replace' || canReplace)) {
            return Promise.resolve(ctx[policyKey]);
        }
        var msg;
        if (isFolder) {
            msg = existingIsDir
                ? t('A folder named "{name}" already exists here. Replace merges into it and overwrites files with the same name.')
                : t('A file named "{name}" already exists here.');
        } else {
            msg = existingIsDir
                ? t('A folder named "{name}" already exists here.')
                : t('A file named "{name}" already exists here.');
        }
        document.getElementById('conflictTitle').textContent = t('Name already in use');
        document.getElementById('conflictMessage').textContent = msg.replace('{name}', name);
        document.getElementById('conflictReplace').disabled = !canReplace;
        var applyAll = document.getElementById('conflictApplyAll');
        applyAll.checked = false;
        document.getElementById('conflictApplyAllRow').style.display = ctx.multi ? '' : 'none';
        document.getElementById('conflictOverlay').classList.add('open');
        return new Promise(function(resolve) {
            conflictResolve = function(choice) {
                if (applyAll.checked) ctx[policyKey] = choice;
                resolve(choice);
            };
        });
    }

    window.resolveConflict = function(choice) {
        document.getElementById('conflictOverlay').classList.remove('open');
        var cb = conflictResolve;
        conflictResolve = null;
        if (cb) cb(choice);
    };

    // jobs: [{file}] for a plain file, [{tree}] for a whole folder tree.
    // destPath is captured when the jobs are queued, so navigating away
    // mid-queue does not redirect the remaining uploads.
    async function runUploadJobs(jobs, destPath) {
        var ctx = newUploadContext(jobs.length > 1);
        for (var i = 0; i < jobs.length; i++) {
            if (jobs[i].tree) {
                await uploadTree(jobs[i].tree, destPath, ctx);
            } else {
                await uploadFile(jobs[i].file, destPath, ctx);
            }
        }
    }

    window.handleFileSelect = function(files) {
        if (!files || files.length === 0) return;
        var jobs = [];
        for (var fi = 0; fi < files.length; fi++) {
            jobs.push({ file: files[fi] });
        }
        var destPath = currentPath;
        trackQueued(files.length, sumSizes(files));
        enqueueUpload(function() { return runUploadJobs(jobs, destPath); });
        document.getElementById('fileInput').value = '';
    };

    // Folder picker (<input webkitdirectory>): every File carries a
    // webkitRelativePath like "myplugin/sub/main.lua". Group them by top-level
    // folder so each selected folder gets a single progress row.
    window.handleFolderSelect = function(files) {
        var input = document.getElementById('folderInput');
        if (files && files.length > 0) {
            // Object.create(null), not {}: a folder named "constructor" or
            // "toString" would otherwise hit the inherited Object.prototype
            // member and never get its own entry.
            var trees = Object.create(null);
            var jobs = [];
            for (var i = 0; i < files.length; i++) {
                var file = files[i];
                var relPath = file.webkitRelativePath || file.name;
                var slash = relPath.indexOf('/');
                if (slash <= 0) {
                    // No folder component — treat it as a plain file upload
                    jobs.push({ file: file });
                    continue;
                }
                var root = relPath.substring(0, slash);
                if (!trees[root]) {
                    trees[root] = { name: root, files: [], dirs: [root] };
                    jobs.push({ tree: trees[root] });
                }
                trees[root].files.push({ file: file, relPath: relPath });
            }
            var destPath = currentPath;
            trackQueued(files.length, sumSizes(files));
            enqueueUpload(function() { return runUploadJobs(jobs, destPath); });
        }
        if (input) input.value = '';
    };

    // Folder picking needs webkitdirectory; hide the CTA where it is missing
    // (notably Android browsers) rather than opening a picker that can't
    // select a folder. Drag and drop still covers desktop browsers.
    if (!('webkitdirectory' in document.createElement('input'))) {
        var folderCta = document.getElementById('btnUploadFolderCta');
        if (folderCta) folderCta.style.display = 'none';
    }

    // ===== Upload progress rows =====
    function newUploadId() {
        return 'upload-' + Date.now() + '-' + Math.random().toString(36).substring(2, 8);
    }

    function createUploadItem(id, name, typeClass) {
        var icon = icons[typeClass] || icons.file;
        var item = document.createElement('div');
        item.className = 'upload-item';
        item.id = id;
        item.innerHTML = '<div class="upload-item-main">' +
            '<span class="upload-item-icon ' + typeClass + '" aria-hidden="true">' + icon + '</span>' +
            '<span class="upload-item-name">' + escapeHtml(name) + '</span>' +
            '</div>' +
            '<div class="progress-bar"><div class="progress-bar-fill" id="' + id + '-bar"></div></div>' +
            '<span class="upload-item-status" id="' + id + '-status">0%</span>';
        document.getElementById('uploadProgress').prepend(item);
    }

    function setUploadProgress(id, fraction, statusText) {
        var pct = Math.max(0, Math.min(100, Math.round(fraction * 100)));
        var bar = document.getElementById(id + '-bar');
        var status = document.getElementById(id + '-status');
        if (bar) bar.style.width = pct + '%';
        if (status) status.textContent = statusText || (pct + '%');
    }

    // Terminal state for a row: successful rows fade out, failed ones stay
    // until the failed-uploads banner takes over (then they fade too).
    function finishUploadItem(id, ok, statusText) {
        var bar = document.getElementById(id + '-bar');
        var status = document.getElementById(id + '-status');
        if (bar) { bar.style.width = '100%'; bar.classList.add(ok ? 'complete' : 'error'); }
        if (status) { status.textContent = statusText; status.classList.add(ok ? 'success' : 'error'); }
        setTimeout(function() {
            var el = document.getElementById(id);
            if (el) el.remove();
        }, ok ? 3000 : 8000);
    }

    function refreshIfShowing(destPath) {
        if (destPath === currentPath) loadFiles();
    }

    // ===== Transfer =====
    /**
     * POST one file to destPath under the given name. onProgress receives
     * bytes uploaded so far. Rejects with an Error carrying the server's
     * message, plus .status and .code ("exists"/"is_dir" on a name clash).
     */
    function sendUpload(file, destPath, name, overwrite, onProgress) {
        var formData = new FormData();
        formData.append('file', file, name || file.name);

        var url = '/api/upload?path=' + encodeURIComponent(destPath) + (overwrite ? '&overwrite=1' : '');
        var xhr = new XMLHttpRequest();
        xhr.open('POST', url);

        if (onProgress) {
            xhr.upload.onprogress = function(e) {
                if (e.lengthComputable) onProgress(e.loaded, e.total);
            };
        }

        return new Promise(function(resolve, reject) {
            xhr.onload = function() {
                if (xhr.status >= 200 && xhr.status < 300) {
                    resolve();
                } else {
                    var err;
                    try {
                        var d = JSON.parse(xhr.responseText);
                        err = new Error(d.error || t('Upload failed:'));
                        err.code = d.code;
                    } catch (e) {
                        err = new Error(t('Upload failed:'));
                    }
                    err.status = xhr.status;
                    reject(err);
                }
            };
            xhr.onerror = function() { reject(new Error(t('Network error'))); };
            xhr.send(formData);
        });
    }

    /**
     * Upload one file into destPath, resolving name clashes first.
     * Returns 'ok', 'skipped' or 'failed'. Failures land in the banner.
     */
    async function uploadFile(file, destPath, ctx, attempt) {
        ctx = ctx || newUploadContext(false);
        var names = await ctx.namesFor(destPath);
        var name = serverFileName(file.name);
        var overwrite = false;
        var existing = names[name.toLowerCase()];
        if (existing) {
            var choice = await askConflict(ctx, name, existing.is_dir, false);
            if (choice === 'skip') {
                showToast(t('Skipped') + ': ' + name, 'info');
                trackDone(file.size);
                return 'skipped';
            }
            if (choice === 'replace') overwrite = true;
            else name = freeName(name, names);
        }

        var id = newUploadId();
        createUploadItem(id, name, getTypeClassFromFilename(name) || 'file');
        try {
            await sendUpload(file, destPath, name, overwrite, function(loaded, total) {
                setUploadProgress(id, total ? loaded / total : 0);
                trackProgress(loaded);
            });
            names[name.toLowerCase()] = { is_dir: false };
            finishUploadItem(id, true, t('Done'));
            trackDone(file.size);
            showToast(name + ' ' + t('uploaded'), 'success');
            refreshIfShowing(destPath);
            return 'ok';
        } catch (err) {
            // A clash the listing did not show (e.g. a file hidden by safe
            // mode, or created meanwhile): learn it and ask once.
            if (err.status === 409 && !attempt) {
                document.getElementById(id) && document.getElementById(id).remove();
                names[name.toLowerCase()] = { is_dir: err.code === 'is_dir' };
                return uploadFile(file, destPath, ctx, 1);
            }
            finishUploadItem(id, false, t('Failed'));
            trackDone(file.size);
            addFailedUpload(file, destPath, err.message);
            showToast(t('Upload failed:') + ' ' + err.message, 'error');
            return 'failed';
        }
    }

    /**
     * Upload a whole folder tree into destPath.
     * tree: {name, files: [{file, relPath}], dirs: [relPath]} where every
     * relPath is relative to destPath and starts with tree.name.
     */
    async function uploadTree(tree, destPath, ctx) {
        ctx = ctx || newUploadContext(false);
        var basePath = destPath === '/' ? '' : destPath;
        var totalFiles = tree.files.length;
        var rootName = tree.name;
        var overwrite = false;

        // Folder name clash: merge-and-replace, upload as "Name (1)", or skip.
        var names = await ctx.namesFor(destPath);
        var existing = names[rootName.toLowerCase()];
        if (existing) {
            var choice = await askConflict(ctx, rootName, existing.is_dir, true);
            if (choice === 'skip') {
                showToast(t('Skipped') + ': ' + rootName, 'info');
                for (var s = 0; s < totalFiles; s++) trackDone(tree.files[s].file.size);
                return;
            }
            if (choice === 'replace') {
                overwrite = true;
            } else {
                rootName = freeName(rootName, names);
            }
        }
        names[rootName.toLowerCase()] = { is_dir: true };
        // Re-root every relative path when the folder was renamed.
        function reroot(rel) {
            return rootName === tree.name ? rel : rootName + rel.substring(tree.name.length);
        }

        var id = newUploadId();
        createUploadItem(id, rootName, 'dir');

        // Lay down the directory tree first so every file has somewhere to land.
        var dirs = collectUploadDirs(tree);
        for (var d = 0; d < dirs.length; d++) {
            try {
                await api('POST', '/api/mkdir', { path: basePath + '/' + reroot(dirs[d]), recursive: true });
            } catch (err) {
                finishUploadItem(id, false, t('Failed'));
                showToast(t('Failed to create folder:') + ' ' + err.message, 'error');
                for (var k = 0; k < totalFiles; k++) {
                    trackDone(tree.files[k].file.size);
                }
                // Earlier mkdirs in this loop may already have landed.
                refreshIfShowing(destPath);
                return;
            }
        }

        var totalBytes = 0;
        for (var b = 0; b < totalFiles; b++) totalBytes += tree.files[b].file.size;

        // One file at a time: the plugin's HTTP server handles a single request
        // at a time, so firing a whole folder at once just stalls on timeouts.
        var doneBytes = 0;
        var failed = 0;
        var lastError = null;
        for (var i = 0; i < totalFiles; i++) {
            var entry = tree.files[i];
            var rel = reroot(entry.relPath);
            var slash = rel.lastIndexOf('/');
            var fileDest = basePath + '/' + rel.substring(0, slash);
            var countText = (i + 1) + '/' + totalFiles;
            try {
                await sendUpload(entry.file, fileDest, entry.file.name, overwrite, function(loaded) {
                    setUploadProgress(id, totalBytes ? (doneBytes + loaded) / totalBytes : 0, countText);
                    trackProgress(loaded);
                });
            } catch (err) {
                failed++;
                lastError = err;
                addFailedUpload(entry.file, fileDest, err.message);
            }
            doneBytes += entry.file.size;
            trackDone(entry.file.size);
            setUploadProgress(id, totalBytes ? doneBytes / totalBytes : 0, countText);
        }

        if (failed === 0) {
            finishUploadItem(id, true, t('Done'));
            showToast(rootName + ' ' + t('uploaded'), 'success');
        } else {
            finishUploadItem(id, false, t('Failed'));
            var summary = t('{n} of {m} files failed to upload')
                .replace('{n}', failed).replace('{m}', totalFiles);
            showToast(summary + (lastError ? ' — ' + lastError.message : ''), 'error');
        }
        refreshIfShowing(destPath);
    }

    /**
     * Directories to create for a tree, ancestors of other entries removed —
     * a recursive mkdir on the deepest path creates them anyway.
     */
    function collectUploadDirs(tree) {
        var seen = Object.create(null);
        var dirs = [];
        function add(dir) {
            if (dir && !seen[dir]) { seen[dir] = true; dirs.push(dir); }
        }
        for (var i = 0; i < tree.dirs.length; i++) add(tree.dirs[i]);
        for (var j = 0; j < tree.files.length; j++) {
            var rel = tree.files[j].relPath;
            var slash = rel.lastIndexOf('/');
            if (slash > 0) add(rel.substring(0, slash));
        }
        dirs.sort();
        var leaves = [];
        for (var k = 0; k < dirs.length; k++) {
            var next = dirs[k + 1];
            if (next && next.substring(0, dirs[k].length + 1) === dirs[k] + '/') continue;
            leaves.push(dirs[k]);
        }
        return leaves;
    }

    // ===== Drag and drop =====
    var dropzone = document.getElementById('dropzone');
    var dropContainer = document.getElementById('dropzoneContainer');

    // Dropped folders arrive as FileSystemEntry objects via the non-standard
    // but universally supported webkitGetAsEntry(); dataTransfer.files alone
    // cannot describe a directory.
    function entryToFile(entry) {
        return new Promise(function(resolve, reject) { entry.file(resolve, reject); });
    }

    // readEntries() returns at most 100 children per call and signals the end
    // with an empty batch, so it has to be drained in a loop.
    function readAllEntries(reader) {
        return new Promise(function(resolve, reject) {
            var all = [];
            (function readBatch() {
                reader.readEntries(function(batch) {
                    if (!batch || batch.length === 0) {
                        resolve(all);
                        return;
                    }
                    all = all.concat(Array.prototype.slice.call(batch));
                    readBatch();
                }, reject);
            })();
        });
    }

    async function walkEntry(entry, prefix, tree) {
        if (entry.isFile) {
            tree.files.push({ file: await entryToFile(entry), relPath: prefix + entry.name });
            return;
        }
        var dirPath = prefix + entry.name;
        tree.dirs.push(dirPath);
        var children = await readAllEntries(entry.createReader());
        for (var i = 0; i < children.length; i++) {
            await walkEntry(children[i], dirPath + '/', tree);
        }
    }

    async function handleDroppedEntries(entries, destPath) {
        var ctx = newUploadContext(entries.length > 1);
        for (var i = 0; i < entries.length; i++) {
            var entry = entries[i];
            if (entry.isFile) {
                try {
                    var file = await entryToFile(entry);
                    trackQueued(1, file.size || 0);
                    await uploadFile(file, destPath, ctx);
                } catch (err) {
                    showToast(t('Upload failed:') + ' ' + err.message, 'error');
                }
                continue;
            }
            var tree = { name: entry.name, files: [], dirs: [] };
            try {
                await walkEntry(entry, '', tree);
            } catch (err) {
                showToast(t('Upload failed:') + ' ' + entry.name, 'error');
                continue;
            }
            trackQueued(tree.files.length, sumSizes(tree.files.map(function(f) { return f.file; })));
            await uploadTree(tree, destPath, ctx);
        }
    }

    document.addEventListener('dragover', function(e) {
        e.preventDefault();
        if (!uploadZoneVisible) {
            uploadZoneVisible = true;
            dropzone.classList.add('visible');
        }
        dropzone.classList.add('active');
    });

    document.addEventListener('dragleave', function(e) {
        if (e.relatedTarget === null || !document.contains(e.relatedTarget)) {
            dropzone.classList.remove('active');
        }
    });

    document.addEventListener('drop', function(e) {
        e.preventDefault();
        dropzone.classList.remove('active');

        // dataTransfer.items is emptied as soon as this handler returns, so the
        // entries have to be pulled out synchronously before any await.
        var items = e.dataTransfer.items;
        var entries = [];
        if (items && items.length > 0 && typeof items[0].webkitGetAsEntry === 'function') {
            for (var i = 0; i < items.length; i++) {
                var entry = items[i].webkitGetAsEntry();
                if (entry) entries.push(entry);
            }
        }

        if (entries.length > 0) {
            var destPath = currentPath;
            enqueueUpload(function() { return handleDroppedEntries(entries, destPath); });
        } else if (e.dataTransfer.files.length > 0) {
            handleFileSelect(e.dataTransfer.files);
        }
    });
