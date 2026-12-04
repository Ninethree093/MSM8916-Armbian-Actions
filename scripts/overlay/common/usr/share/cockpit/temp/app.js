// 温度页 —— 每 5 秒跑一次 `temp`，把 sensor 画成卡片
//
// `temp` 的输出是 pipe 分隔的：名称|标签|毫摄氏度
// 解析放在前端做，后端保持"只读 sysfs、几行 shell"的简单形态。

(function () {
  "use strict";

  // hwmon 里的名字 → 人话
  var FRIENDLY = {
    cpu0_1_thermal: "CPU 0/1",
    cpu2_3_thermal: "CPU 2/3",
    gpu_thermal:    "GPU",
    modem_thermal:  "4G 模块",
    camera_thermal: "摄像头",
    pm8916_thermal: "电源管理 (PM8916)",
    cpu_thermal:    "CPU",
    soc_thermal:    "SoC"
  };

  var cards = document.getElementById("cards");
  var summary = document.getElementById("summary");
  var errBox = document.getElementById("err");
  var autoBox = document.getElementById("auto");
  var timer = null;

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  // 等级：正常 / 偏热 / 烫
  function level(c) {
    if (c >= 75) return "hot";
    if (c >= 60) return "warm";
    return "ok";
  }
  function levelText(c) {
    if (c >= 75) return "偏烫";
    if (c >= 60) return "偏热";
    return "正常";
  }

  function render(text) {
    var rows = String(text || "").split("\n").filter(function (l) { return l.indexOf("|") > 0; });
    if (!rows.length) {
      cards.innerHTML = '<p class="empty">没读到温度传感器（内核可能没编 tsens 驱动）</p>';
      summary.textContent = "无传感器";
      return;
    }

    var max = -999, html = "";
    rows.forEach(function (line) {
      var f = line.split("|");
      var name = f[0], label = f[1] || "temp";
      var c = parseInt(f[2], 10) / 1000;
      if (!isFinite(c)) return;
      if (c > max) max = c;

      var title = FRIENDLY[name] || name;
      // 内核没给 label 时 sysfs 里就是 temp1 / temp2，这种当没有
      var sub = (label && !/^temp\d*$/.test(label)) ? label : "";
      var pct = Math.max(0, Math.min(100, Math.round((c - 30) / 60 * 100)));  // 30–90°C 映射到 0–100%

      html += '<div class="card ' + level(c) + '">' +
                '<div class="card-head">' +
                  '<span class="card-title">' + esc(title) + "</span>" +
                  (sub ? '<span class="card-sub">' + esc(sub) + "</span>" : "") +
                "</div>" +
                '<div class="card-temp">' + c.toFixed(0) + '<span class="unit">°C</span></div>' +
                '<div class="bar"><i style="width:' + pct + '%"></i></div>' +
                '<div class="card-foot">' + levelText(c) + "</div>" +
              "</div>";
    });

    cards.innerHTML = html;
    summary.textContent = "最高 " + max.toFixed(0) + "°C · 共 " + rows.length + " 个传感器";
  }

  function load() {
    errBox.hidden = true;
    cockpit.spawn(["/usr/local/bin/temp"], { superuser: "try", err: "message" })
      .then(render)
      .catch(function (e) {
        errBox.hidden = false;
        errBox.textContent = "读取失败：" + (e && e.message ? e.message : e);
      });
  }

  function setupAuto() {
    if (timer) { clearInterval(timer); timer = null; }
    if (autoBox.checked) timer = setInterval(load, 5000);
  }

  document.getElementById("refresh").addEventListener("click", load);
  autoBox.addEventListener("change", setupAuto);

  load();
  setupAuto();
}());
