// 端口页 —— 列出监听端口，HTTP 类端口可点开
//
// 数据来源三条命令（都通过 cockpit.spawn 直接 exec，不经 shell）：
//   ss -Htlnp   静态 TCP 监听
//   ss -Hulnp   UDP
//   docker ps   把映射端口关联到容器名
//
// 为什么用 ss 而不是 lsof/sshd：ss 属于 iproute2，镜像里本来就有（网络排查
// 必装），不需要额外依赖。-p 需要 root，所以 spawn 带 superuser: "try"。

(function () {
  "use strict";

  // 端口 → 已知服务。/  开头表示"可能是 HTTP"，可以做链接。
  var KNOWN = {
    22:    { name: "SSH",              web: false },
    53:    { name: "DNS",              web: false },
    67:    { name: "DHCP",             web: false },
    80:    { name: "HTTP",             web: true  },
    90:    { name: "Cockpit",           web: true  },
    111:   { name: "rpcbind",          web: false },
    443:   { name: "HTTPS",            web: true  },
    1883:  { name: "MQTT",             web: false },
    2049:  { name: "NFS",              web: false },
    2375:  { name: "Docker API",       web: false },
    2376:  { name: "Docker API (TLS)", web: false },
    3000:  { name: "SimAdmin",         web: true  },
    5000:  { name: "Flask/常见 Web",   web: true  },
    5001:  { name: "Dockge",           web: true  },
    5432:  { name: "PostgreSQL",       web: false },
    6379:  { name: "Redis",            web: false },
    7991:  { name: "fn-knock",         web: true  },
    8000:  { name: "常见 Web",         web: true  },
    8080:  { name: "常见 Web",         web: true  },
    8081:  { name: "常见 Web",         web: true  },
    8443:  { name: "HTTPS 备用",       web: true  },
    8807:  { name: "DPanel",           web: true  },
    8888:  { name: "常见 Web",         web: true  },
    9000:  { name: "常见 Web",         web: true  },
    9090:  { name: "mihomo 控制/面板",  web: true  },
    9091:  { name: "常见 Web",         web: true  },
    27017: { name: "MongoDB",          web: false }
  };

  // 这些端口默认走 https
  var TLS_PORTS = { 443: 1, 8443: 1, 90: 1, 2376: 1 };

  var tbody = document.getElementById("rows");
  var summary = document.getElementById("summary");
  var errBox = document.getElementById("err");

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  // "0.0.0.0:22" / "[::]:22" / "127.0.0.1:8080" → { host, port }
  function splitAddr(s) {
    var i = s.lastIndexOf(":");
    if (i < 0) return null;
    var host = s.slice(0, i);
    var port = parseInt(s.slice(i + 1), 10);
    if (isNaN(port)) return null;
    if (host.charAt(0) === "[") host = host.slice(1, -1); // 去掉 IPv6 方括号
    return { host: host, port: port };
  }

  function parseUsers(line) {
    // users:(("sshd",pid=1,fd=3),("foo",pid=2,fd=4))
    var names = [];
    var re = /\(\("([^"]+)",pid=(\d+)/g;
    var m;
    while ((m = re.exec(line)) !== null) {
      names.push(m[1] + "/" + m[2]);
    }
    return names.join(", ");
  }

  function isLoopback(host) {
    return host === "127.0.0.1" || host === "::1" || host.indexOf("127.") === 0;
  }

  function parseSS(out, proto) {
    var rows = [];
    String(out || "").split("\n").forEach(function (line) {
      line = line.trim();
      if (!line) return;
      // State Recv-Q Send-Q Local Peer [users:(...)]
      var f = line.split(/\s+/);
      if (f.length < 5) return;
      var local = splitAddr(f[3]);
      if (!local) return;
      rows.push({
        proto: proto,
        port: local.port,
        addr: f[3],
        host: local.host,
        proc: parseUsers(line)
      });
    });
    return rows;
  }

  // docker ps 的 Ports 字段：0.0.0.0:8807->8080/tcp, :::8807->8080/tcp
  function parseDocker(out) {
    var map = {};
    String(out || "").split("\n").forEach(function (line) {
      if (!line.trim()) return;
      var tab = line.indexOf("\t");
      if (tab < 0) return;
      var name = line.slice(0, tab);
      var ports = line.slice(tab + 1);
      var re = /:(\d+)->/g;
      var m;
      while ((m = re.exec(ports)) !== null) {
        map[m[1]] = name;
      }
    });
    return map;
  }

  function buildRow(r, dockerMap, hostname) {
    var known = KNOWN[r.port] || null;
    var loop = isLoopback(r.host);
    var container = dockerMap[String(r.port)] || "";
    var web = known && known.web && !loop;

    var scheme = TLS_PORTS[r.port] ? "https" : "http";
    var url = scheme + "://" + hostname + ":" + r.port + "/";

    var portCell = web
      ? '<a class="port" href="' + esc(url) + '" target="_blank" rel="noopener noreferrer">' + r.port + "</a>"
      : '<span class="port">' + r.port + "</span>";

    var nameCell = known ? esc(known.name) : "";
    if (container) {
      nameCell += ' <span class="tag">容器 ' + esc(container) + "</span>";
    }
    if (loop) {
      nameCell += ' <span class="tag">仅本机</span>';
    }

    var act = web
      ? '<a class="port" href="' + esc(url) + '" target="_blank" rel="noopener noreferrer">打开</a>'
      : (loop
          ? '<span class="addr">本机可访问</span>'
          : '<button class="copy" data-addr="' + esc(r.addr) + '" type="button">复制地址</button>');

    return "<tr>" +
      "<td>" + portCell + "</td>" +
      '<td class="c-proto">' + r.proto + "</td>" +
      '<td class="addr">' + esc(r.addr) + "</td>" +
      '<td class="proc">' + esc(r.proc || "—") + "</td>" +
      '<td class="name">' + nameCell + "</td>" +
      '<td class="c-act">' + act + "</td>" +
      "</tr>";
  }

  function render(tcp, udp, dockerOut) {
    var hostname = window.location.hostname;
    var dockerMap = parseDocker(dockerOut);
    var rows = parseSS(tcp, "TCP").concat(parseSS(udp, "UDP"));

    // 同一个端口可能在 IPv4/IPv6 上各监听一次，合并显示成一条
    var merged = {};
    rows.forEach(function (r) {
      var key = r.proto + "/" + r.port;
      if (!merged[key]) {
        merged[key] = r;
      } else if (merged[key].host !== r.host) {
        // 0.0.0.0 和 :: 同时存在时保留更"通用"的那个
        if (r.host === "0.0.0.0" || r.host === "::") merged[key] = r;
      }
    });

    var list = Object.keys(merged).map(function (k) { return merged[k]; });
    list.sort(function (a, b) {
      if (a.port !== b.port) return a.port - b.port;
      return a.proto < b.proto ? -1 : 1;
    });

    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="empty">没有监听端口</td></tr>';
    } else {
      tbody.innerHTML = list.map(function (r) {
        return buildRow(r, dockerMap, hostname);
      }).join("");
    }

    summary.textContent = "共 " + list.length + " 个监听 · " +
      new Date().toLocaleTimeString("zh-CN", { hour12: false });

    Array.prototype.forEach.call(tbody.querySelectorAll("button.copy"), function (b) {
      b.addEventListener("click", function () {
        var a = b.getAttribute("data-addr");
        if (navigator.clipboard) {
          navigator.clipboard.writeText(a);
          var old = b.textContent;
          b.textContent = "已复制";
          setTimeout(function () { b.textContent = old; }, 1200);
        }
      });
    });
  }

  function showError(msg) {
    errBox.hidden = false;
    errBox.textContent = "读取端口失败：" + msg;
  }

  function load() {
    errBox.hidden = true;
    tbody.innerHTML = '<tr><td colspan="6" class="empty">读取中…</td></tr>';

    var opt = { superuser: "try", err: "message" };
    var tcpP = cockpit.spawn(["ss", "-Htlnp"], opt).catch(function () { return ""; });
    var udpP = cockpit.spawn(["ss", "-Hulnp"], opt).catch(function () { return ""; });
    var docP = cockpit.spawn(["docker", "ps", "--format", "{{.Names}}\t{{.Ports}}"], opt)
      .catch(function () { return ""; });

    Promise.all([tcpP, udpP, docP]).then(function (res) {
      render(res[0], res[1], res[2]);
    }).catch(function (e) {
      showError(e && e.message ? e.message : String(e));
    });
  }

  document.getElementById("refresh").addEventListener("click", load);
  load();
})();
