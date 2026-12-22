/**
 * 大肥鱼实时监控服务
 *
 * 后台常驻进程，每 N 秒检查大肥鱼的 memory.json，
 * 发现新的 [TASK:...] 标记后：
 *   1. 写入 task-inbox.json（供 MiMo Desktop 或其他执行器取走）
 *   2. 标记为已处理，避免重复触发
 *
 * 同时监听 task-outbox.json，把执行结果注入大肥鱼记忆，
 * 让她下次对话时能转告用户。
 *
 * 启动方式：node monitor.js
 * 停止：Ctrl+C 或 关闭终端
 */

const fs = require('node:fs');
const path = require('node:path');

// === 配置 ===
const POLL_INTERVAL_MS = 5000; // 5 秒轮询一次

const PET_MEMORY_PATH = path.join(
  'E:\\dsh-home\\.dsh\\profiles\\web\\node_modules\\dsh-pet\\data',
  'memory.json'
);
const BRIDGE_DIR = path.join('E:\\dsh-home\\.dsh\\dsh-pet\\bridge');
const TASK_INBOX = path.join(BRIDGE_DIR, 'task-inbox.json');
const TASK_OUTBOX = path.join(BRIDGE_DIR, 'task-outbox.json');
const PROCESSED_FILE = path.join(BRIDGE_DIR, 'processed-tasks.json');
const LOG_FILE = path.join(BRIDGE_DIR, 'monitor.log');

// === 工具函数 ===

function log(msg) {
  const line = `[${new Date().toISOString()}] ${msg}`;
  console.log(line);
  try {
    fs.appendFileSync(LOG_FILE, line + '\n', 'utf-8');
  } catch {}
}

function readJson(filePath) {
  try {
    return JSON.parse(fs.readFileSync(filePath, 'utf-8'));
  } catch {
    return null;
  }
}

function writeJson(filePath, data) {
  try {
    fs.writeFileSync(filePath, JSON.stringify(data, null, 2), 'utf-8');
  } catch (e) {
    log(`ERROR writing ${filePath}: ${e.message}`);
  }
}

function ensureDir() {
  if (!fs.existsSync(BRIDGE_DIR)) {
    fs.mkdirSync(BRIDGE_DIR, { recursive: true });
  }
}

// === 核心逻辑 ===

/**
 * 从大肥鱼记忆中找到所有 [TASK:xxx] 标记
 */
function extractTasksFromMemory(memoryData) {
  const tasks = [];
  const msgs = memoryData?.main?.main?.messages || [];

  for (const msg of msgs) {
    if (msg.role !== 'assistant') continue;
    const content = msg.content || '';
    // 嵌套方括号容忍：内层完整方括号组不在首个 ] 处截断（Codex 提案 2026-12-23；
    // 兼容纯文本/嵌套 [P0:]/同条多任务三形态，推演见交付说明）
    const regex = /\[TASK:((?:\[[^\]]*\]|[^\]])+?)\]/g;
    let match;
    while ((match = regex.exec(content)) !== null) {
      tasks.push({
        id: `task-${msg.ts}`,
        ts: msg.ts,
        description: match[1].trim(),
        status: 'detected',
      });
    }
  }
  return tasks;
}

/**
 * 把执行结果注入大肥鱼记忆，让她能转告用户
 */
function injectResultIntoMemory(memoryData, taskId, result) {
  const msgs = memoryData?.main?.main?.messages;
  if (!msgs) return memoryData;

  const now = Date.now();
  msgs.push({
    role: 'user',
    content: `[助手回报] 任务 ${taskId} 结果：${result}`,
    ts: now,
  });
  msgs.push({
    role: 'assistant',
    content: `小宇~刚才的任务办好啦！${result}`,
    ts: now,
  });

  return memoryData;
}

/**
 * 主循环
 */
function mainLoop() {
  ensureDir();

  // 加载已处理的任务 ID 集合
  const processed = new Set(
    readJson(PROCESSED_FILE)?.ids || []
  );

  // 记录上次文件修改时间，避免无变化时重复解析
  let lastMtime = 0;
  let lastOutboxMtime = 0;

  log('=== 大肥鱼实时监控服务启动 ===');
  log(`轮询间隔: ${POLL_INTERVAL_MS / 1000} 秒`);
  log(`监听文件: ${PET_MEMORY_PATH}`);
  log(`已处理任务数: ${processed.size}`);

  const timer = setInterval(() => {
    try {
      // --- 检查大肥鱼记忆 ---
      const memStat = fs.existsSync(PET_MEMORY_PATH)
        ? fs.statSync(PET_MEMORY_PATH)
        : null;

      if (memStat && memStat.mtimeMs !== lastMtime) {
        lastMtime = memStat.mtimeMs;
        const memoryData = readJson(PET_MEMORY_PATH);
        if (memoryData) {
          const allTasks = extractTasksFromMemory(memoryData);

          // 找出未处理的新任务
          const newTasks = allTasks.filter(t => !processed.has(t.id));

          if (newTasks.length > 0) {
            // 写入 inbox
            const inbox = readJson(TASK_INBOX) || { tasks: [] };
            for (const task of newTasks) {
              inbox.tasks.push({ ...task, status: 'pending', submittedAt: Date.now() });
              processed.add(task.id);
              log(`新任务: [${task.id}] ${task.description}`);
            }
            writeJson(TASK_INBOX, inbox);

            // 保存已处理集合
            writeJson(PROCESSED_FILE, { ids: [...processed] });
          }
        }
      }

      // --- 检查 outbox（执行结果）---
      const outStat = fs.existsSync(TASK_OUTBOX)
        ? fs.statSync(TASK_OUTBOX)
        : null;

      if (outStat && outStat.mtimeMs !== lastOutboxMtime) {
        lastOutboxMtime = outStat.mtimeMs;
        const outbox = readJson(TASK_OUTBOX);

        if (outbox?.queue && outbox.queue.length > 0) {
          const memoryData = readJson(PET_MEMORY_PATH);
          if (memoryData) {
            for (const item of outbox.queue) {
              log(`收到结果: [${item.id}] ${item.result.substring(0, 80)}`);
              injectResultIntoMemory(memoryData, item.id, item.result);
            }
            writeJson(PET_MEMORY_PATH, memoryData);
          }
          // 清空 outbox
          writeJson(TASK_OUTBOX, { queue: [] });
        }
      }
    } catch (e) {
      log(`ERROR in loop: ${e.message}`);
    }
  }, POLL_INTERVAL_MS);

  // 优雅退出
  process.on('SIGINT', () => {
    clearInterval(timer);
    log('=== 服务停止 ===');
    process.exit(0);
  });
}

mainLoop();