// Docker 服务页 —— Docker 守护进程启停 + DPanel 容器面板开关
//
// 为什么单独做这个页：镜像里去掉了社区那个 cockpit-dockermanager（英文、
// 只做容器管理），但两个高频操作它都不覆盖：
//   1. 把 Docker 停掉省内存（464MB 的机器，不跑容器时能省约 50MB 常驻）
//   2. 把 DPanel 这个面板本身拉起来 / 停掉
//
// 启停守护进程用 systemctl（不用 docker CLI）——这样 Docker 已经停掉时也能
// 从页面把它启动起来。DPanel 用仓库里那个 dpanel 脚本，不重复实现 compose 逻辑。

(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };

  var stateEl = $("state");
  var msgEl = $("msg");
  var warnEl = $("warn");

  var btnStart = $("btn-start");
  var btnStop = $("btn-stop");
  var btnRestart = $("btn-restart");

  var dpCard = $("dpanel-card");
  var dpState = $("dpanel-state");
  var dpOpen = $("dp-open");
  var dpUp = $("dp-up");
  var dpDown = $("dp-down");
  var dpHint = $("dp-hint");
  var dpLog = $("dp-log");

  var busy = false;
  var dpBusy = false;

  function spawn(argv, opt) {
    return cockpit.spawn(argv, opt || { superuser: "try", err: "message" });
  }

  function showMsg(text) {
    msgEl.hidden = !text;
    msgEl.textContent = text || "";
  }

  function setBusy(b) {
    busy = b;
    [btnStart, btnStop, btnRestart].forEach(function (x) {
      if (x) x.disabled = b;
    });
  }

  // ---------- Docker 守护进程 ----------

  function getState() {
    return spawn([
      "systemctl", "show", "docker",
      "-p", "ActiveState", "-p", "SubState", "-p", "UnitFileState", "--no-pager"
    ]).then(function (out) {
      var m = {};
      String(out).split("\n").forEach(function (l) {
        var i = l.indexOf("=");
        if (i > 0) m[l.slice(0, i)] = l.slice(i + 1).trim();
      });
      return m;
    });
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
      showMsg("提示：docker.service 是 disabled，开机不会自动启动。\n" +
              "改成自启：systemctl enable docker");
    }
  }

  function renderStats() {
    spawn(["docker", "ps", "-q"]).then(function (out) {
      $("n-containers").textContent = String(out).split("\n").filter(function (x) { return x.trim(); }).length;
    }).catch(function () { $("n-containers").textContent = "—"; });

    spawn(["docker", "images", "-q"]).then(function (out) {
      $("n-images").textContent = String(out).split("\n").filter(function (x) { return x.trim(); }).length;
    }).catch(function () { $("n-images").textContent = "—"; });

    spawn(["docker", "system", "df", "--format", "{{.Size}}"]).then(function (out) {
      var s = String(out).split("\n").map(function (x) { return x.trim(); }).filter(Boolean);
      $("d-disk").textContent = s.length ? s.join(" / ") : "—";
    }).catch(function () { $("d-disk").textContent = "—"; });

    spawn(["docker", "version", "--format", "{{.Server.Version}}"]).then(function (out) {
      $("d-ver").textContent = String(out).trim() || "—";
    }).catch(function () { $("d-ver").textContent = "—"; });
  }

  function renderMirrors() {
    spawn(["docker", "info", "--format", "{{json .RegistryConfig.Mirrors}}"]).then(function (out) {
      var txt = String(out).trim();
      if (!txt || txt === "null") return;
      var list = JSON.parse(txt);
      if (!list || !list.length) return;
      $("mirrors").innerHTML = list.map(function (m) {
        return "<li>" + String(m).replace(/[<>&]/g, "") + "</li>";
      }).join("");
      $("mirror-card").hidden = false;
    }).catch(function () {});
  }

  function refresh() {
    return getState().then(function (s) {
      renderState(s.ActiveState, s.SubState, s.UnitFileState);
      renderStats();
      renderMirrors();
      renderDpanel();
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
        .then(function () { return new Promise(function (r) { setTimeout(r, 1200); }); })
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

  // ---------- DPanel ----------

  // 「打开」是个 <a>，不是 <button>：button 没有 href，赋了也不生效（踩过）。
  // 用 class 控制禁用态，href 只在真正可点时才有值。
  function setOpen(url) {
    if (url) {
      dpOpen.href = url;
      dpOpen.classList.remove("disabled");
      dpOpen.setAttribute("aria-disabled", "false");
    } else {
      dpOpen.removeAttribute("href");
      dpOpen.classList.add("disabled");
      dpOpen.setAttribute("aria-disabled", "true");
    }
  }

  function renderDpanel() {
    // dpanel 脚本不存在（老镜像）就整块隐藏
    spawn(["test", "-x", "/usr/local/bin/dpanel"]).then(function () {
      dpCard.hidden = false;
      pollDpanel();
    }).catch(function () {
      dpCard.hidden = true;
    });
  }

  function pollDpanel() {
    spawn(["docker", "inspect", "dpanel", "--format", "{{.State.Status}}"])
      .then(function (out) {
        var st = String(out).trim();
        if (st === "running") {
          dpState.textContent = "运行中";
          dpState.className = "state on";
          setOpen("http://" + location.hostname + ":8807/");
          dpHint.textContent = "面板地址 http://" + location.hostname + ":8807/";
        } else {
          dpState.textContent = st ? "已停止（" + st + "）" : "已停止";
          dpState.className = "state off";
          setOpen(null);
          dpHint.textContent = "容器已存在但没在跑，点「启动」即可。";
        }
        dpUp.disabled = dpBusy || st === "running";
        dpDown.disabled = dpBusy || !st;
      })
      .catch(function () {
        // inspect 失败 = 容器还没创建过（镜像也没拉）
        dpState.textContent = "未部署";
        dpState.className = "state off";
        setOpen(null);
        dpUp.disabled = dpBusy;
        dpDown.disabled = true;
        dpHint.textContent = "首次启动会从镜像源拉取 dpanel/dpanel:lite（约 80MB），需要联网。";
      });
  }

  function runDpanel(verb, label) {
    if (dpBusy) return;
    dpBusy = true;
    dpUp.disabled = true;
    dpDown.disabled = true;
    setOpen(null);
    dpLog.hidden = false;
    dpLog.textContent = label + "中…\n";

    var proc = spawn(["/usr/local/bin/dpanel", verb], { superuser: "try", err: "out" });
    if (proc.stream) {
      proc.stream(function (data) { dpLog.textContent += data; });
    }
    proc.then(function () {
      dpLog.textContent += "\n✓ " + label + "完成\n";
      dpBusy = false;
      // 等容器状态落定再刷新
      setTimeout(function () {
        pollDpanel();
        renderStats();
      }, 1500);
    }).catch(function (e) {
      dpLog.textContent += "\n✗ " + label + "失败：" + (e && e.message ? e.message : e) + "\n";
      dpBusy = false;
      pollDpanel();
    });
  }

  dpUp.addEventListener("click", function () { runDpanel("up", "启动"); });
  dpDown.addEventListener("click", function () { runDpanel("down", "停止"); });

  refresh();
})();
