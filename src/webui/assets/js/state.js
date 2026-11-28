// 跨模块共享的可变状态。所有模块只通过该对象读写，
// 避免拆分后再次出现隐式全局变量。
export const state = {
  activeJobId: '',
  isRunning: false,
  qpsHistory: [],
  maxPoints: 50,
  selectedNodeIds: new Set(),
  clusterNodes: [],
  authRequired: false,
  submissionPending: false,
  displayedJob: '',
  displayedResults: '',
  endpointLoading: false,
  statusLoading: false,
  statusDisconnected: false,
  lastStatusUpdate: null,
  endpointReports: new Map(),
  endpointSort: new Map(),
  historyJobs: [],
  historyLoading: false,
  historyFailed: false,
  historyReportId: '',
};
