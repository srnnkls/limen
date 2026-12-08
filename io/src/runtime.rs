//! Where the holder's socket, lock, store and spool live.

use std::fs;
use std::io;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// The private directory shared by the shim and the holder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Runtime {
    root: PathBuf,
}

impl Runtime {
    /// The directory `LIMEN_RUNTIME_DIR` names, else `$XDG_RUNTIME_DIR/limen`, else
    /// `$TMPDIR/limen-$USER`, reading variables through `var`.
    pub fn from_env(var: impl Fn(&str) -> Option<String>) -> Self {
        let set = |name: &str| var(name).filter(|value| !value.is_empty());
        let root = if let Some(dir) = set("LIMEN_RUNTIME_DIR") {
            PathBuf::from(dir)
        } else if let Some(dir) = set("XDG_RUNTIME_DIR") {
            Path::new(&dir).join("limen")
        } else {
            let tmp = set("TMPDIR").unwrap_or_else(|| "/tmp".into());
            let user = set("USER").unwrap_or_else(|| "user".into());
            Path::new(&tmp).join(format!("limen-{user}"))
        };
        Self { root }
    }

    /// The runtime at `root`.
    #[must_use]
    pub fn at(root: PathBuf) -> Self {
        Self { root }
    }

    /// The holder's socket.
    #[must_use]
    pub fn socket(&self) -> PathBuf {
        self.root.join("io.sock")
    }

    /// The lock the owning holder keeps for its lifetime.
    #[must_use]
    pub fn lock(&self) -> PathBuf {
        self.root.join("io.lock")
    }

    /// The holder's store.
    #[must_use]
    pub fn store(&self) -> PathBuf {
        self.root.join("io.redb")
    }

    /// Where hooks leave events while the holder is down.
    #[must_use]
    pub fn spool(&self) -> PathBuf {
        self.root.join("spool")
    }

    /// Where hooks record the session each hc terminal was last labelled with.
    #[must_use]
    pub fn labels(&self) -> PathBuf {
        self.root.join("labels")
    }

    /// Creates the directory with mode 700, refusing one others can enter.
    ///
    /// # Errors
    ///
    /// Fails when the directory cannot be created or is open to other users.
    pub fn ensure(&self) -> io::Result<()> {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&self.root)?;
        let mode = fs::metadata(&self.root)?.permissions().mode();
        if mode & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("{} is open to other users", self.root.display()),
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::Runtime;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

    fn env<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        move |name| {
            pairs
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_owned())
        }
    }

    #[test]
    fn prefers_the_explicit_directory_then_xdg_then_tmp() {
        assert_eq!(
            Runtime::from_env(env(&[
                ("LIMEN_RUNTIME_DIR", "/a"),
                ("XDG_RUNTIME_DIR", "/b")
            ])),
            Runtime::at(PathBuf::from("/a"))
        );
        assert_eq!(
            Runtime::from_env(env(&[("XDG_RUNTIME_DIR", "/b")])),
            Runtime::at(PathBuf::from("/b/limen"))
        );
        assert_eq!(
            Runtime::from_env(env(&[("TMPDIR", "/t/"), ("USER", "u")])),
            Runtime::at(PathBuf::from("/t/limen-u"))
        );
    }

    #[test]
    fn refuses_a_directory_others_can_enter() {
        let dir = tempfile::tempdir().unwrap();
        let runtime = Runtime::at(dir.path().join("limen"));
        runtime.ensure().unwrap();
        let root = dir.path().join("limen");
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(runtime.ensure().is_err());
    }
}
