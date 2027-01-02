// The relay for the Gluon in daily use. The same as worker.js, but it wakes that app and not Gluon Dev.
import worker, { Place as Any } from "./worker.js";

const ours = (env) => ({ ...env, EDITION: "release" });

export class Place extends Any {
  constructor(ctx, env) {
    super(ctx, ours(env));
  }
}
export default { fetch: (request, env) => worker.fetch(request, ours(env)) };
