#!/usr/bin/env python3
"""Run the compatibility workflow's reporting steps against small fixtures."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/CompatibilityTest.yml"


def workflow_step(marker):
    lines = WORKFLOW.read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == marker)
    start = next(i for i in range(start + 1, len(lines)) if lines[i].strip() == "run: |")
    result = []
    for line in lines[start + 1 :]:
        if not line.strip():
            result.append("")
        elif line.startswith("          "):
            result.append(line[10:])
        else:
            break
    return "\n".join(result) + "\n"


def run_step(script, cwd, env):
    return subprocess.run(
        ["bash", "-c", script], cwd=cwd, env=env, text=True, capture_output=True
    )


class CompatibilityWorkflowTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env_file = self.root / "github_env"
        self.summary_file = self.root / "summary"
        self.env = os.environ.copy()
        self.env.update(GITHUB_ENV=str(self.env_file), GITHUB_STEP_SUMMARY=str(self.summary_file))

    def test_diff_continues_when_optional_symbols_are_absent(self):
        kernel = self.root / "kernel"
        (kernel / "net/ipv4").mkdir(parents=True)
        (kernel / "net/ipv4/tcp_bbr.c").write_text("int bbr_lt_bw_sampling;\n")
        bbr = self.root / "bbr_v3.c"
        bbr.write_text("/* no optional symbols */\n")
        script = workflow_step("id: diff_analysis").replace("/tmp/tcp_bbr_v3.c", str(bbr))

        result = run_step(script, kernel, self.env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 file changed", result.stdout)
        self.assertIn("RESULT_REPLACE=✅", self.env_file.read_text(encoding="utf-8"))

    def test_download_failures_are_reported_separately(self):
        mocks = self.root / "bin"
        mocks.mkdir()
        git = mocks / "git"
        git.write_text("#!/usr/bin/env bash\nexit 1\n")
        git.chmod(0o755)
        curl = mocks / "curl"
        curl.write_text(
            "#!/usr/bin/env bash\n"
            "while [[ $# -gt 0 ]]; do\n"
            '  if [[ "$1" == -o ]]; then shift; printf "no feature markers\\n" > "$1"; exit 0; fi\n'
            "  shift\n"
            "done\nexit 1\n"
        )
        curl.chmod(0o755)
        self.env["PATH"] = str(mocks) + os.pathsep + self.env["PATH"]

        kernel_script = workflow_step("id: download_kernel")
        kernel_script = kernel_script.replace("${{ matrix.branch }}", "mainline")
        kernel_script = kernel_script.replace("${{ matrix.version }}", "7.3")
        kernel_script = kernel_script.replace("${{ matrix.repo }}", "torvalds/linux")
        kernel_result = run_step(kernel_script, self.root, self.env)
        self.assertEqual(kernel_result.returncode, 0, kernel_result.stderr)

        bbr_script = workflow_step("id: download_bbr")
        bbr_script = bbr_script.replace("${{ env.GOOGLE_BBR_URL }}", "https://example.invalid/bbr.c")
        bbr_script = bbr_script.replace("/tmp/tcp_bbr_v3.c", str(self.root / "bbr.c"))
        bbr_result = run_step(bbr_script, self.root, self.env)
        self.assertEqual(bbr_result.returncode, 0, bbr_result.stderr)

        values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertIn("❌", values["RESULT_KERNEL_DOWNLOAD"])
        self.assertIn("⚠️", values["RESULT_BBR_DOWNLOAD"])
        self.assertEqual(values["BBR_SOURCE_READY"], "true")
        self.assertNotIn("KERNEL_SOURCE_READY", values)

        expressions = {
            "matrix.branch": "mainline",
            "matrix.version": "7.3",
            "env.RESULT_KERNEL_DOWNLOAD": values["RESULT_KERNEL_DOWNLOAD"],
            "env.RESULT_BBR_DOWNLOAD": values["RESULT_BBR_DOWNLOAD"],
            "env.RESULT_REPLACE": "⏭️ 跳过",
            "env.RESULT_COMPILE": "⏭️ 跳过",
            "env.RESULT_API_CHECK": "⏭️ 跳过",
            "env.ISSUES": "",
        }
        summary_script = workflow_step("- name: 📊 生成测试报告")
        summary_script = re.sub(
            r"\$\{\{\s*(.*?)\s*\}\}", lambda match: expressions[match.group(1)], summary_script
        )
        summary_result = run_step(summary_script, self.root, self.env)
        self.assertEqual(summary_result.returncode, 0, summary_result.stderr)
        summary = self.summary_file.read_text(encoding="utf-8")
        self.assertIn("内核源码下载 | ❌ 克隆失败", summary)
        self.assertIn("BBRv3 源码下载 | ⚠️", summary)
        self.assertIn("❌ 源码获取失败", summary)

    def test_compile_test_uses_valid_bbr_and_fq_kconfig_symbols(self):
        compile_script = workflow_step("id: compile_test")
        self.assertIn("--enable DEFAULT_BBR", compile_script)
        self.assertIn("--enable DEFAULT_FQ", compile_script)
        self.assertIn("--set-str DEFAULT_TCP_CONG bbr", compile_script)
        self.assertIn("--set-str DEFAULT_NET_SCH fq", compile_script)
        self.assertNotIn("DEFAULT_TCP_CONG_BBR", compile_script)
        self.assertNotIn("DEFAULT_NET_SCH_FQ", compile_script)

    def test_api_check_excludes_tcp_bbr_c_and_searches_net_and_linux_headers(self):
        api_script = workflow_step("id: api_check")
        for glob_pat in ("include/net/*.h", "include/linux/*.h", "include/uapi/linux/*.h", "net/ipv4/*.h"):
            self.assertIn(glob_pat, api_script)
        self.assertIn('"$tcp_file" != "net/ipv4/tcp_bbr.c"', api_script)

        kernel = self.root / "kernel_api"
        (kernel / "include/net").mkdir(parents=True)
        (kernel / "include/linux").mkdir(parents=True)
        (kernel / "net/ipv4").mkdir(parents=True)
        (kernel / "include/net/tcp.h").write_text("void cong_control(void);\n", encoding="utf-8")
        (kernel / "include/net/inet_connection_sock.h").write_text(
            "void inet_csk_defined_in_net_hdr(void);\n", encoding="utf-8"
        )
        (kernel / "include/linux/compiler.h").write_text("#define WRITE_ONCE(x, v) ((x) = (v))\n", encoding="utf-8")
        (kernel / "net/ipv4/tcp_output.c").write_text("void tcp_defined_in_tcp_c(void) {}\n", encoding="utf-8")
        (kernel / "net/ipv4/tcp_bbr.c").write_text(
            "void f(void) {\n"
            "  inet_csk_defined_in_net_hdr();\n"
            "  WRITE_ONCE(a, 1);\n"
            "  tcp_defined_in_tcp_c();\n"
            "  tcp_missing_sym();\n"
            "}\n",
            encoding="utf-8",
        )

        api_env = dict(self.env, ISSUES="")
        missing_res = run_step(api_script, kernel, api_env)
        self.assertEqual(missing_res.returncode, 0, missing_res.stderr)
        values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertIn("⚠️", values["RESULT_API_CHECK"])
        self.assertIn("tcp_missing_sym", values["ISSUES"])
        self.assertNotIn("inet_csk_defined_in_net_hdr", values["ISSUES"])
        self.assertNotIn("WRITE_ONCE", values["ISSUES"])
        self.assertNotIn("tcp_defined_in_tcp_c", values["ISSUES"])

        self.env_file.write_text("", encoding="utf-8")
        (kernel / "include/net/tcp.h").write_text(
            "void cong_control(void);\nvoid tcp_missing_sym(void);\n", encoding="utf-8"
        )
        ok_res = run_step(api_script, kernel, api_env)
        self.assertEqual(ok_res.returncode, 0, ok_res.stderr)
        ok_values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertEqual(ok_values["RESULT_API_CHECK"], "✅ API 兼容性检查通过")

    def test_api_check_handles_google_bbr_v3_patterns_whole_word_and_kfunc(self):
        api_script = workflow_step("id: api_check")
        kernel = self.root / "kernel_bbrv3"
        (kernel / "include/net").mkdir(parents=True)
        (kernel / "include/linux").mkdir(parents=True)
        (kernel / "include/uapi/linux").mkdir(parents=True)
        (kernel / "net/ipv4").mkdir(parents=True)
        (kernel / "include/net/tcp.h").write_text(
            "struct tcp_congestion_ops { void (*cong_control)(void); };\nvoid tcp_foobar(void);\n",
            encoding="utf-8",
        )
        (kernel / "include/uapi/linux/inet_diag.h").write_text(
            "struct tcp_bbr_info { int bbr_bw_lo; };\n", encoding="utf-8"
        )
        (kernel / "include/linux/btf.h").write_text(
            "int register_btf_kfunc_id_set(void);\n", encoding="utf-8"
        )
        (kernel / "net/ipv4/tcp_dctcp.h").write_text(
            "static inline void tcp_dctcp_helper(void) {}\n", encoding="utf-8"
        )
        base_bbr = (
            '#include "tcp_dctcp.h"\n'
            "enum tcp_bbr_phase { BBR_STARTUP };\n"
            "static struct tcp_congestion_ops tcp_bbr_cong_ops = {};\n"
            "static const struct btf_kfunc_id_set tcp_bbr_kfunc_set = {};\n"
            "BTF_KFUNCS_START(tcp_bbr_check_kfunc_ids)\n"
            "BTF_ID_FLAGS(func, bbr_init)\n"
            "BTF_KFUNCS_END(tcp_bbr_check_kfunc_ids)\n"
            "static void bbr_init(struct sock *sk) {\n"
            "    struct tcp_bbr_info info;\n"
            "    tcp_dctcp_helper();\n"
            "    tcp_foobar();\n"
            "    register_btf_kfunc_id_set();\n"
            "}\n"
        )
        (kernel / "net/ipv4/tcp_bbr.c").write_text(base_bbr, encoding="utf-8")

        api_env = dict(self.env, ISSUES="")
        ok_res = run_step(api_script, kernel, api_env)
        self.assertEqual(ok_res.returncode, 0, ok_res.stderr)
        ok_values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertEqual(ok_values["RESULT_API_CHECK"], "✅ API 兼容性检查通过")

        self.env_file.write_text("", encoding="utf-8")
        (kernel / "net/ipv4/tcp_bbr.c").write_text(
            base_bbr.replace("BTF_ID_FLAGS(func, bbr_init)", "BTF_ID_FLAGS(func, bbr_init)\nBTF_ID_FLAGS(func, missing_kfunc)")
            + "\nvoid extra(void) { tcp_foo(); }\n",
            encoding="utf-8",
        )
        bad_res = run_step(api_script, kernel, api_env)
        self.assertEqual(bad_res.returncode, 0, bad_res.stderr)
        bad_values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertIn("⚠️", bad_values["RESULT_API_CHECK"])
        self.assertIn("tcp_foo", bad_values["ISSUES"])
        self.assertIn("缺失kfunc:missing_kfunc", bad_values["ISSUES"])

    def test_api_check_handles_large_file_kfunc_without_sigpipe(self):
        api_script = workflow_step("id: api_check")
        kernel = self.root / "kernel_large"
        (kernel / "include/net").mkdir(parents=True)
        (kernel / "include/linux").mkdir(parents=True)
        (kernel / "net/ipv4").mkdir(parents=True)
        (kernel / "include/net/tcp.h").write_text("void cong_control(void);\n", encoding="utf-8")
        (kernel / "include/linux/btf.h").write_text(
            "int register_btf_kfunc_id_set(void);\n", encoding="utf-8"
        )
        padding = "/* padding line for >64KB pipe buffer test */\n" * 3500
        bbr_source = (
            "static void bbr_init(struct sock *sk) {}\n"
            + padding
            + "BTF_KFUNCS_START(tcp_bbr_check_kfunc_ids)\n"
            + "BTF_ID_FLAGS(func, bbr_init)\n"
            + "BTF_KFUNCS_END(tcp_bbr_check_kfunc_ids)\n"
        )
        self.assertGreater(len(bbr_source), 128 * 1024)
        (kernel / "net/ipv4/tcp_bbr.c").write_text(bbr_source, encoding="utf-8")

        res = run_step(api_script, kernel, dict(self.env, ISSUES=""))
        self.assertEqual(res.returncode, 0, res.stderr)
        values = dict(line.split("=", 1) for line in self.env_file.read_text(encoding="utf-8").splitlines())
        self.assertEqual(values["RESULT_API_CHECK"], "✅ API 兼容性检查通过")


if __name__ == "__main__":
    unittest.main()
