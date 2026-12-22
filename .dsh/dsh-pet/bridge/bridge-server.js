/**
 * 大肥鱼 → MiMo Desktop 桥接服务
 *
 * 使用方式：node bridge-server.js
 *
 * 工作流程：
 *   1. 监听大肥鱼 memory.json 的变化
 *   2. 发现 [TASK:描述] 标记 → 写入 task-inbox.json
 *   3. MiMo Desktop 轮询 task-inbox.json，执行任务
 *   4. 执行结果写入 task-outbox.json
 *   5. 本服务检测到结果 → 写入大肥鱼记忆，让她转告用户
 */

const fs = require('node:fs');
const path = require('node:path');

// === 配置 ===
const BRIDGE_DIR = path.join(__dirname);
const TASK_INBOX = path.join(BRIDGE_DIR, 'task-inbox.json');
const TASK_OUTBOX = path.join(BRIDGE_DIR, 'task-outbox.json');
const TASK_LOG = path.join(BRIDGE_DIR, 'task-log.jsonl');

// 大肥鱼数据目录（从备份推断，实际运行位置可能需要调整）
const PET_DATA_DIR = 'E:\\dsh-home\\.dsh\\dsh-pet';

function ensureFiles() {
  if (!fs.existsSync(BRIDGE_DIR)) fs.mkdirSync(BRIDGE_DIR, { recursive: true });
  if (!fs.existsSync(TASK_INBOX)) {
    fs.writeFileSync(TASK_INBOX, JSON.stringify({ tasks: [] }, null, 2));
  }
  if (!fs.existsSync(TASK_OUTBOX)) {
    fs.writeFileSync(TASK_OUTBOX, JSON.stringify({ queue: [] }, null, 2));
  }
}

function appendLog(entry) {
  const line = JSON.stringify({ ...entry, ts: Date.now() }) + '\n';
  fs.appendFileSync(TASK_LOG, line, 'utf-8');
}

function readJsonSafe(filePath) {
  try {
    return JSON.parse(fs.readFileSync(filePath, 'utf-8'));
  } catch {
    return null;
  }
}

// === 外部接口：MiMo Desktop 可以通过这些函数交互 ===

/**
 * 提交一个任务给大肥鱼（MiMo Desktop 调用）
 */
function submitTask(description, source) {
  ensureFiles();
  const inbox = readJsonSafe(TASK_INBOX) || { tasks: [] };
  const task = {
    id: `task-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
    description,
    source: source || 'mimo-desktop',
    createdAt: Date.now(),
    status: 'pending',
  };
  inbox.tasks.push(task);
  fs.writeFileSync(TASK_INBOX, JSON.stringify(inbox, null, 2));
  appendLog({ type: 'task-submitted', task });
  console.log(`[bridge] 任务已提交: ${task.id} - ${description}`);
  return task;
}

/**
 * 回报任务结果（MiMo Desktop 执行完毕后调用）
 */
function reportResult(taskId, result) {
  ensureFiles();
  const outbox = readJsonSafe(TASK_OUTBOX) || { queue: [] };
  outbox.queue.push({
    id: taskId,
    result,
    completedAt: Date.now(),
  });
  fs.writeFileSync(TASK_OUTBOX, JSON.stringify(outbox, null, 2));
  appendLog({ type: 'result-reported', taskId, result: result.substring(0, 200) });
  console.log(`[bridge] 结果已回报: ${taskId}`);
}

/**
 * 检查是否有待处理的回报（大肥鱼侧轮询）
 */
function consumeResults() {
  const outbox = readJsonSafe(TASK_OUTBOX);
  if (!outbox || !outbox.queue || outbox.queue.length === 0) return [];
  const results = [...outbox.queue];
  fs.writeFileSync(TASK_OUTBOX, JSON.stringify({ queue: [] }, null, 2));
  return results;
}

/**
 * 检查 inbox 中的新任务（MiMo Desktop 侧轮询）
 */
function consumeTasks() {
  const inbox = readJsonSafe(TASK_INBOX);
  if (!inbox || !inbox.tasks || inbox.tasks.length === 0) return [];
  const tasks = [...inbox.tasks];
  fs.writeFileSync(TASK_INBOX, JSON.stringify({ tasks: [] }, null, 2));
  return tasks;
}

// === 命令行模式 ===
if (require.main === module) {
  ensureFiles();
  console.log('[bridge] 大肥鱼桥接服务已启动');
  console.log(`[bridge] 工作目录: ${BRIDGE_DIR}`);
  console.log('');
  console.log('命令:');
  console.log('  node bridge-server.js status     - 查看当前状态');
  console.log('  node bridge-server.js submit <描述> - 提交任务');
  console.log('  node bridge-server.js result <id> <结果> - 回报结果');
  console.log('  node bridge-server.js consume-tasks  - 取出待执行任务');
  console.log('  node bridge-server.js consume-results - 取出已完成回报');
  console.log('');

  const args = process.argv.slice(2);
  const cmd = args[0];

  if (cmd === 'submit') {
    const task = submitTask(args.slice(1).join(' '), 'cli');
    console.log(JSON.stringify(task));
  } else if (cmd === 'result') {
    reportResult(args[1], args.slice(2).join(' '));
  } else if (cmd === 'consume-tasks') {
    console.log(JSON.stringify(consumeTasks()));
  } else if (cmd === 'consume-results') {
    console.log(JSON.stringify(consumeResults()));
  } else if (cmd === 'status') {
    const inbox = readJsonSafe(TASK_INBOX);
    const outbox = readJsonSafe(TASK_OUTBOX);
    console.log(JSON.stringify({
      pendingTasks: inbox?.tasks?.length || 0,
      pendingResults: outbox?.queue?.length || 0,
    }));
  } else {
    // 默认：监听模式（每 3 秒检查一次）
    console.log('[bridge] 进入监听模式，等待任务...');
    setInterval(() => {
      const tasks = consumeTasks();
      const results = consumeResults();
      if (tasks.length > 0) {
        console.log(`[bridge] 发现 ${tasks.length} 个新任务`);
      }
      if (results.length > 0) {
        console.log(`[bridge] 发现 ${results.length} 个结果回报`);
        for (const r of results) {
          console.log(`  → ${r.id}: ${r.result.substring(0, 100)}`);
        }
      }
    }, 3000);
  }
}

module.exports = { submitTask, reportResult, consumeTasks, consumeResults };