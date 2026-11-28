// Orphaned Jobs dashboard behaviour.
//
// Served as a file because Sidekiq's Content-Security-Policy blocks inline
// <script> blocks and on* attributes. Select-all and confirm dialogs are
// handled by Sidekiq's own application.js (.check_all, data-confirm).
(function () {
  "use strict";

  var REFRESH_INTERVAL_MS = 30000;

  function selectedCount() {
    return document.querySelectorAll(".assured-jobs input[name='jids[]']:checked").length;
  }

  function updateBulkButtons() {
    var disabled = selectedCount() === 0;
    document.querySelectorAll(".assured-jobs .aj-bulk-action").forEach(function (button) {
      button.disabled = disabled;
    });
  }

  function init() {
    var page = document.querySelector(".assured-jobs[data-auto-refresh]");
    if (!page) { return; }

    // "change" does not fire when Sidekiq's select-all ticks boxes from script,
    // so listen for clicks on the whole form as well.
    page.addEventListener("change", updateBulkButtons);
    page.addEventListener("click", function () { window.setTimeout(updateBulkButtons, 0); });
    updateBulkButtons();

    // Refresh the list, but never while the user has rows selected.
    window.setInterval(function () {
      if (selectedCount() === 0) { window.location.reload(); }
    }, REFRESH_INTERVAL_MS);
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
