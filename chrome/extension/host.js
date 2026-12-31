// What Safari does in another way: chrome/safari/host.js stands in its place there.
const HOST = 'com.quantum_box.gluon_dev';

// Starts the host for one question.
export const connectHost = () => chrome.runtime.connectNative(HOST);
// Who asks, as the browser describes it.
export const senderOf = (sender) => sender;
