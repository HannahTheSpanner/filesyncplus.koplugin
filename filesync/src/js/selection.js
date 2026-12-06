    // ===== Multi-select =====
    // Rows carry a checkbox; ticked paths live in selectedPaths (state.js).
    // The selection bar appears as soon as one item is ticked.

    function getSelectedEntries() {
        var out = [];
        for (var i = 0; i < currentEntries.length; i++) {
            if (selectedPaths[currentEntries[i].path]) out.push(currentEntries[i]);
        }
        return out;
    }

    // Drop selections that are no longer listed (deleted, moved, filtered out).
    function pruneSelection() {
        var listed = Object.create(null);
        for (var i = 0; i < currentEntries.length; i++) listed[currentEntries[i].path] = true;
        for (var p in selectedPaths) {
            if (!listed[p]) delete selectedPaths[p];
        }
    }

    function updateSelectionBar() {
        var bar = document.getElementById('selectionBar');
        if (!bar) return;
        var count = getSelectedEntries().length;
        bar.classList.toggle('visible', count > 0);
        document.body.classList.toggle('has-selection', count > 0);
        document.getElementById('selectionCount').textContent =
            t('{n} selected').replace('{n}', count);
        var all = document.getElementById('selectAllCheckbox');
        all.checked = count > 0 && count === currentEntries.length;
        all.indeterminate = count > 0 && count < currentEntries.length;
    }

    window.onSelectChange = function(idx, checked) {
        var entry = currentEntries[idx];
        if (!entry) return;
        if (checked) selectedPaths[entry.path] = true;
        else delete selectedPaths[entry.path];
        var row = document.querySelector('.file-item[data-idx="' + idx + '"]');
        if (row) row.classList.toggle('is-selected', !!checked);
        updateSelectionBar();
    };

    window.toggleSelectAll = function(checked) {
        selectedPaths = Object.create(null);
        if (checked) {
            for (var i = 0; i < currentEntries.length; i++) selectedPaths[currentEntries[i].path] = true;
        }
        renderFiles(currentEntries);
    };

    window.clearSelection = function() {
        selectedPaths = Object.create(null);
        renderFiles(currentEntries);
    };

    // ===== Results report =====
    // Shows per-item failures of a batch operation; successes are summarised.
    function showReport(title, summary, failures) {
        document.getElementById('reportTitle').textContent = title;
        document.getElementById('reportSummary').textContent = summary;
        var list = document.getElementById('reportList');
        var html = '';
        for (var i = 0; i < failures.length; i++) {
            html += '<li><span class="report-name">' + escapeHtml(failures[i].name) + '</span>' +
                '<span class="report-error">' + escapeHtml(failures[i].error) + '</span></li>';
        }
        list.innerHTML = html;
        document.getElementById('reportOverlay').classList.add('open');
    }

    window.hideReport = function() {
        document.getElementById('reportOverlay').classList.remove('open');
    };

    window.closeReport = function(e) {
        if (e.target === document.getElementById('reportOverlay')) hideReport();
    };

    function baseName(path) {
        var trimmed = String(path || '').replace(/\/+$/, '');
        return trimmed.substring(trimmed.lastIndexOf('/') + 1) || trimmed;
    }

    // Report the outcome of a batch call (resolved data or rejected error).
    function reportBatch(data, okMsg, title) {
        var results = (data && data.results) || [];
        var failures = [];
        for (var i = 0; i < results.length; i++) {
            if (!results[i].success) {
                failures.push({ name: baseName(results[i].path), error: results[i].error || t('Failed') });
            }
        }
        var succeeded = (data && data.succeeded) || 0;
        if (failures.length === 0) {
            showToast(okMsg.replace('{n}', succeeded), 'success');
            return;
        }
        showReport(title,
            t('{n} of {m} items failed').replace('{n}', failures.length).replace('{m}', results.length),
            failures);
    }

    // ===== Batch delete =====
    window.deleteSelected = function() {
        var entries = getSelectedEntries();
        if (entries.length === 0) return;
        var names = [];
        var hasDir = false;
        var hasSdr = false;
        for (var i = 0; i < entries.length; i++) {
            names.push(entries[i].name + (entries[i].is_dir ? '/' : ''));
            if (entries[i].is_dir && !entries[i].is_empty) hasDir = true;
            if (!entries[i].is_dir && entries[i].has_sdr) hasSdr = true;
        }
        showConfirm(
            t('Delete selected'),
            t('Delete these {n} items?').replace('{n}', entries.length),
            t('Delete'),
            async function() {
                var body = { paths: entries.map(function(e) { return e.path; }) };
                if (hasSdr) body.delete_sdr = document.getElementById('confirmSdrCheckbox').checked;
                var data;
                try {
                    data = await api('POST', '/api/delete', body);
                } catch (err) {
                    data = err.data;
                    if (!data || !data.results) {
                        showToast(t('Delete failed:') + ' ' + err.message, 'error');
                        return;
                    }
                }
                reportBatch(data, t('{n} items deleted'), t('Some items could not be deleted'));
                loadFiles();
            },
            hasSdr,
            hasDir ? t('Selected folders will be deleted with everything inside them.') : '',
            names
        );
    };

    // ===== Move dialog =====
    // A lazily loaded folder tree: each level is fetched with dirs_only=1
    // when it is first expanded, so large libraries never load all at once.
    var moveState = null; // {entries, dest, onDone}

    window.moveSelected = function() {
        var entries = getSelectedEntries();
        if (entries.length > 0) moveItems(entries);
    };

    /**
     * Open the Move dialog for a list of entries ({path, name, is_dir}).
     * onDone runs after a successful (or partly successful) move.
     */
    window.moveItems = function(entries, onDone) {
        if (!entries || entries.length === 0) return;
        moveState = { entries: entries, dest: null, onDone: onDone };
        var title = entries.length === 1
            ? t('Move: {name}').replace('{name}', entries[0].name)
            : t('Move {n} items').replace('{n}', entries.length);
        document.getElementById('moveTitle').textContent = title;
        var tree = document.getElementById('moveTree');
        tree.innerHTML = '';
        tree.appendChild(buildMoveNode({ name: t('Home'), path: '/', is_empty: false }, 0));
        selectMoveDest('/');
        toggleMoveNode('/');
        document.getElementById('moveOverlay').classList.add('open');
    };

    // A folder cannot be moved into itself or anything below it.
    function isBlockedDest(path) {
        for (var i = 0; i < moveState.entries.length; i++) {
            var e = moveState.entries[i];
            if (e.is_dir && (path === e.path || path.indexOf(e.path + '/') === 0)) return true;
        }
        return false;
    }

    // True when every item already lives in path (moving would be a no-op).
    function isCurrentParent(path) {
        for (var i = 0; i < moveState.entries.length; i++) {
            if (getParentPath(moveState.entries[i].path) !== path) return false;
        }
        return true;
    }

    function buildMoveNode(dir, depth) {
        var node = document.createElement('div');
        node.className = 'move-node';
        node.dataset.path = dir.path;
        var blocked = isBlockedDest(dir.path);
        var row = document.createElement('div');
        row.className = 'move-row' + (blocked ? ' disabled' : '') +
            (dir.name && dir.name.charAt(0) === '.' ? ' is-hidden' : '');
        row.style.paddingInlineStart = (8 + depth * 16) + 'px';

        var toggle = document.createElement('button');
        toggle.type = 'button';
        toggle.className = 'move-toggle';
        toggle.setAttribute('aria-label', t('Expand'));
        toggle.textContent = '▸';
        if (dir.is_empty || blocked) toggle.style.visibility = 'hidden';
        toggle.onclick = function(ev) { ev.stopPropagation(); toggleMoveNode(dir.path); };

        var label = document.createElement('span');
        label.className = 'move-label';
        label.innerHTML = icons.dir + '<span></span>';
        label.lastChild.textContent = dir.name;

        row.appendChild(toggle);
        row.appendChild(label);
        if (!blocked) {
            row.onclick = function() { selectMoveDest(dir.path); };
            row.ondblclick = function() { toggleMoveNode(dir.path); };
        }
        var children = document.createElement('div');
        children.className = 'move-children';
        node.appendChild(row);
        node.appendChild(children);
        node._depth = depth;
        return node;
    }

    function findMoveNode(path) {
        var nodes = document.querySelectorAll('#moveTree .move-node');
        for (var i = 0; i < nodes.length; i++) {
            if (nodes[i].dataset.path === path) return nodes[i];
        }
        return null;
    }

    async function toggleMoveNode(path) {
        var node = findMoveNode(path);
        if (!node) return;
        var children = node.lastChild;
        var toggle = node.firstChild.firstChild;
        if (node.classList.contains('expanded')) {
            node.classList.remove('expanded');
            toggle.textContent = '▸';
            return;
        }
        node.classList.add('expanded');
        toggle.textContent = '▾';
        if (node._loaded) return;
        node._loaded = true;
        children.innerHTML = '<div class="move-loading">' + escapeHtml(t('Loading...')) + '</div>';
        try {
            var params = new URLSearchParams({ path: path, dirs_only: '1', hidden: showHidden ? '1' : '0' });
            var data = await api('GET', '/api/files?' + params);
            children.innerHTML = '';
            for (var i = 0; i < data.entries.length; i++) {
                children.appendChild(buildMoveNode(data.entries[i], node._depth + 1));
            }
            if (data.entries.length === 0) {
                toggle.style.visibility = 'hidden';
            }
        } catch (err) {
            node._loaded = false;
            children.innerHTML = '<div class="move-loading error">' + escapeHtml(err.message) + '</div>';
        }
    }

    function selectMoveDest(path) {
        moveState.dest = path;
        var rows = document.querySelectorAll('#moveTree .move-row');
        for (var i = 0; i < rows.length; i++) rows[i].classList.remove('selected');
        var node = findMoveNode(path);
        if (node) node.firstChild.classList.add('selected');
        var same = isCurrentParent(path);
        document.getElementById('moveDest').textContent = same
            ? t('Already in this folder')
            : t('Destination:') + ' ' + (path === '/' ? t('Home') : path);
        document.getElementById('moveConfirm').disabled = same || isBlockedDest(path);
    }

    window.hideMove = function() {
        document.getElementById('moveOverlay').classList.remove('open');
        moveState = null;
    };

    window.closeMove = function(e) {
        if (e.target === document.getElementById('moveOverlay')) hideMove();
    };

    window.confirmMove = async function() {
        if (!moveState || !moveState.dest) return;
        var st = moveState;
        hideMove();
        var dest = st.dest;
        try {
            if (st.entries.length === 1) {
                await api('POST', '/api/move', { path: st.entries[0].path, dest: dest });
                showToast(t('Moved successfully'), 'success');
            } else {
                var data;
                try {
                    data = await api('POST', '/api/move', {
                        paths: st.entries.map(function(e) { return e.path; }),
                        dest: dest
                    });
                } catch (err) {
                    if (!err.data || !err.data.results) throw err;
                    data = err.data;
                }
                reportBatch(data, t('{n} items moved'), t('Some items could not be moved'));
            }
            if (st.onDone) st.onDone();
        } catch (err) {
            showToast(t('Move failed:') + ' ' + err.message, 'error');
        }
        loadFiles();
    };

    // ===== Hidden files toggle =====
    // Only meaningful with safe mode off: safe mode always hides dotfiles.
    function updateHiddenToggle() {
        var btn = document.getElementById('btnHiddenToggle');
        if (!btn) return;
        btn.style.display = currentSafeMode ? 'none' : '';
        btn.innerHTML = showHidden ? icons.eye : icons.eyeOff;
        btn.setAttribute('aria-pressed', showHidden ? 'true' : 'false');
        var label = showHidden ? t('Hide hidden files') : t('Show hidden files');
        btn.title = label;
        btn.setAttribute('aria-label', label);
    }

    window.toggleHiddenFiles = function() {
        showHidden = !showHidden;
        try { localStorage.setItem(HIDDEN_STORAGE_KEY, showHidden ? '1' : '0'); } catch (e) {}
        updateHiddenToggle();
        loadFiles();
    };
