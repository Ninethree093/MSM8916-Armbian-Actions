// Docker 服务页 —— Docker 守护进程启停 + DPanel 容器面板开关
//
// 为什么单独做这个页：镜像里去掉了社区那个 cockpit-dockermanager（英文、
// 只做容器管理），但两个高频操作它都不覆盖：
//   1. 把 Docker 停掉省内存（464MB 的机器，不跑容器时能省约 50MB 常驻）
//   2. 把 DPanel 这个面板本身拉起来 / 停掉
//
// 启停守护进程用 systemctl（不用 docker CLI）——这样 Docker 已经停掉时也能
// 从页面把它启动起来。DPanel 用仓库里那个 dpanel 脚本，不重复实现 compose 逻辑。
//
// 策略与 Cockpit「应用」页 / svc up|down 完全一致：
//   启动 = systemctl start + enable（断电重启后仍然起来）
//   停止 = systemctl stop  + disable（不会自己回来）
//
// 为什么必须连 docker.socket 一起停：docker.socket 是 socket 激活单元，
// 只要它还 active，任何人念一句 `docker ps`（包括本页的统计刷新）就会
// 把 docker.service 拉起来 —— 用户看到的就是「点了停止，过两秒又自己启动」。
// 所以停止要先断 socket、再停 service，最后把两个都 disable。

(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };

  var stateEl = $("state");
  var msgEl = $("msg");
  var warnEl = $("warn");
  var autoEl = $("auto");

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

  function propsOf(unit) {
    return spawn([
      "systemctl", "show", unit,
      "-p", "ActiveState", "-p", "SubState", "-p", "UnitFileState", "--no-pager"
    ]).then(function (out) {
      var m = {};
      String(out).split("\n").forEach(function (l) {
        var i = l.indexOf("=");
        if (i > 0) m[l.slice(0, i)] = l.slice(i + 1).trim();
      });
      return m;
    }).catch(function () {
      return {};
    });
  }

  // service 决定「跑没跑」，socket 决定「会不会被 docker 客户端一句话叫醒」
  function getState() {
    return Promise.all([propsOf("docker"), propsOf("docker.socket")]).then(function (r) {
      return { svc: r[0] || {}, sock: r[1] || {} };
    });
  }

  function renderState(svc, sock) {
    var running = svc.ActiveState === "active";
    stateEl.textContent = running ? "运行中" : (svc.ActiveState === "activating" ? "启动中…" : "已停止");
    stateEl.className = "state " + (running ? "on" : "off");

    btnStart.disabled = busy || running;
    btnStop.disabled = busy || !running;
    btnRestart.disabled = busy || !running;

    warnEl.hidden = !running || busy;

    // 自启状态跟「应用」页一个口径：service 和 socket 都 enabled 才算「是」
    var auto = svc.UnitFileState === "enabled" && sock.UnitFileState === "enabled";
    if (autoEl) {
      autoEl.textContent = "开机自启：" + (auto ? "是（断电重启后仍会起来）" : "否");
      autoEl.className = "sub " + (auto ? "ok" : "");
    }
  }

  function renderStats(running) {
    if (!running) {
      // 关键：Docker 停着时绝对不能去调 docker CLI。
      // docker.socket 还在的话，`docker ps` 会触发 socket 激活，把它拉起来。
      ["n-containers", "n-images", "d-disk", "d-ver"].forEach(function (id) {
        var el = $(id);
        if (el) el.textContent = "—";
      });
      return;
    }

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
      var running = s.svc.ActiveState === "active";
      renderState(s.svc, s.sock);
      renderStats(running);
      if (running) {
        // 只有真在跑才调 docker CLI：否则 inspect/info 这种「看一眼」的调用
        // 也会踩到 socket 激活，把刚停掉的 Docker 又拉起来。
        renderMirrors();
        renderDpanel();
      } else {
        renderDockerOff();
      }
    }).catch(function (e) {
      stateEl.textContent = "读取失败";
      stateEl.className = "state off";
      showMsg("读取 docker.service 状态失败：" + (e && e.message ? e.message : e));
    });
  }

  // Docker 停着的时候，DPanel 卡片显示「Docker 未运行」，按钮全灰
  function renderDockerOff() {
    dpCard.hidden = false;
    dpState.textContent = "Docker 未运行";
    dpState.className = "state off";
    setOpen(null);
    dpUp.disabled = true;
    dpDown.disabled = true;
    dpHint.textContent = "先启动 Docker，DPanel 才能起来。";
    var mc = $("mirror-card");
    if (mc) mc.hidden = true;
  }

  // 顺序执行一串 systemctl，单个失败不挡后面（disable 一个已 disabled 的单元会报错）
  function runSteps(steps) {
    var i = 0, firstErr = null;
    function next() {
      if (i >= steps.length) return Promise.resolve(firstErr);
      var argv = steps[i++];
      return spawn(argv).catch(function (e) {
        if (!firstErr) firstErr = e;
      }).then(next);
    }
    return next();
  }

  function action(verb, label) {
    return function () {
      setBusy(true);
      showMsg("");

      var steps, done;
      if (verb === "stop") {
        steps = [
          ["systemctl", "stop", "docker.socket"],   // 先断 socket 激活
          ["systemctl", "stop", "docker"],
          ["systemctl", "disable", "docker.socket"],
          ["systemctl", "disable", "docker"]
        ];
        done = "Docker 已停止，并取消开机自启（不会再自己起来）";
      } else if (verb === "start") {
        steps = [
          ["systemctl", "start", "docker.socket"],
          ["systemctl", "start", "docker"],
          ["systemctl", "enable", "docker.socket"],
          ["systemctl", "enable", "docker"]
        ];
        done = "Docker 已启动，并设为开机自启（断电重启后仍会起来）";
      } else {
        steps = [["systemctl", "restart", "docker"]];
        done = "Docker 已重启（自启状态未变）";
      }

      runSteps(steps)
        .then(function (err) {
          if (err) {
            showMsg(label + "失败：" + (err && err.message ? err.message : err));
          } else {
            showMsg(done);
          }
          return new Promise(function (r) { setTimeout(r, 800); });
        })
        .then(refresh)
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
