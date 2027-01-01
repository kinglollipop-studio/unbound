import { roleSelector } from "./index.mjs";

// New installs must not discover or restore project notes by project title.
export default roleSelector({ notesBySession: true });
