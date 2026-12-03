// Docker 服务页 —— 只管守护进程的启停，不做容器管理
//
// 为什么单独做这个页：镜像里去掉了社区那个 cockpit-dockermanager（英文、
// 只做容器管理），但「把 Docker 停掉 / 起来」是高频操作，尤其在这台 464MB
// 的机器上 —— 不用 Docker 时停掉能省下 50MB 常驻。
//
// 全部操作走 systemctl，不用 docker CLI，这样 Docker 已经停掉时也能启动它。

(function () {
  "use strict";

  var stateEl = document.getElementById("state");
  var msgEl = document.getElementById("msg");
  var warnEl = document.getElementById("warn");
  var nContainers = document.getElementById("n-containers");
  var nImages = document.getElementById("n-images");
  var dDisk = document.getElementById("d-disk");
  var dVer = document.getElementById("d-ver");

  var btnStart = document.getElementById("btn-start");
  var btnStop = document.getElementById("btn-stop");
  var btnRestart = document.getElementById("btn-restart");

  var busy = false;

  function spawn(argv, opt) {
    return cockpit.spawn(argv, opt || { superuser: "try", err: "message" });
  }

  // 一次调用拿状态，避免多次 spawn
  function getState() {
    return spawn([
      "systemctl", "show", "docker",
      "-p", "ActiveState", "-p", "SubState", "-p", "UnitFileState",
      "--no-pager"
    ]).then(function (out) {
      var m = {};
      String(out).split("\n").forEach(function (l) {
        var i = l.indexOf("=");
        if (i > 0) m[l.slice(0, i)] = l.slice(i + 1).trim();
      });
      return m;
    });
  }

  function showMsg(text) {
    msgEl.hidden = !text;
    msgEl.textContent = text || "";
  }

  function setBusy(b) {
    busy = b;
    [btnStart, btnStop, btnRestart].forEach(function (x) { x.disabled = b; });
  }

  function renderState(active, sub, unitFile) {
    var running = active === "active";
    stateEl.textContent = running ? "运行中" : (active === "activating" ? "启动中…" : "已停止");
    stateEl.className = "state " + (running ? "on" : "off");

    btnStart.disabled = busy || running;
    btnStop.disabled = busy || !running;
    btnRestart.disabled = busy || !running;

    warnEl.hidden = running;

    if (unitFile === "disabled") {
      showMsg("提示：docker.service 处于 disabled 状态，开机不会自动启动。\n" +
              "想改成开机自启：systemctl enable docker");
    }
  }

  // Docker 没跑时这些命令都会失败，用 catch 兜住显示 “—”
  function renderStats() {
    spawn(["docker", "ps", "-q"]).then(function (out) {
      var n = String(out).split("\n").filter(function (x) { return x.trim(); }).length;
      nContainers.textContent = n;
    }).catch(function () { nContainers.textContent = "—"; });

    spawn(["docker", "images", "-q"]).then(function (out) {
      var n = String(out).split("\n").filter(function (x) { return x.trim(); }).length;
      nImages.textContent = n;
    }).catch(function () { nImages.textContent = "—"; });

    spawn(["docker", "system", "df", "--format", "{{.Size}}"]).then(function (out) {
      // 输出三行：Images / Containers / Local Volumes，取总和显示最大那项
      var sizes = String(out).split("\n").map(function (s) { return s.trim(); }).filter(Boolean);
      dDisk.textContent = sizes.length ? sizes.join(" / ") : "—";
    }).catch(function () { dDisk.textContent = "—"; });

    spawn(["docker", "version", "--format", "{{.Server.Version}}"]).then(function (out) {
      dVer.textContent = String(out).trim() || "—";
    }).catch(function () { dVer.textContent = "—"; });
  }

  function refresh() {
    return getState().then(function (s) {
      renderState(s.ActiveState, s.SubState, s.UnitFileState);
      renderStats();
    }).catch(function (e) {
      stateEl.textContent = "读取失败";
      stateEl.className = "state off";
      showMsg("读取 docker.service 状态失败：" + (e && e.message ? e.message : e));
    });
  }

  function action(verb, label) {
    return function () {
      setBusy(true);
      showMsg("");
      spawn(["systemctl", verb, "docker"])
        .then(function () {
          // systemctl 是异步的，start/stop 返回时状态可能还在切换，
          // 给一点时间再读，否则按钮状态会闪一下
          return new Promise(function (r) { setTimeout(r, 1200); });
        })
        .then(refresh)
        .catch(function (e) {
          showMsg(label + "失败：" + (e && e.message ? e.message : e));
        })
        .then(function () { setBusy(false); });
    };
  }

  btnStart.addEventListener("click", action("start", "启动"));
  btnStop.addEventListener("click", action("stop", "停止"));
  btnRestart.addEventListener("click", action("restart", "重启"));

  // DPanel 的链接：只有它真的在监听才给可点，否则给个提示
  spawn(["ss", "-Htln", "sport = :8807"]).then(function (out) {
    var a = document.getElementById("dpanel");
    if (String(out).trim()) {
      a.href = (location.protocol === "https:" ? "http" : "http") + "://" +
               location.hostname + ":8807/";
      a.target = "_blank";
      a.rel = "noopener noreferrer";
    } else {
      a.removeAttribute("href");
      a.title = "DPanel 未启动（在设备上执行 dpanel up）";
      a.style.opacity = ".5";
      a.style.cursor = "default";
    }
  }).catch(function () {});

  refresh();
})();
