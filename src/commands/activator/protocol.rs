use serde::{Deserialize, Serialize};

fn present_operation<'de, D: serde::Deserializer<'de>>(de: D) -> Result<Option<String>, D::Error> {
    String::deserialize(de).map(Some)
}

#[derive(Debug, Deserialize, Serialize)]
pub struct Request {
    pub id: String,
    #[serde(
        default,
        deserialize_with = "present_operation",
        skip_serializing_if = "Option::is_none"
    )]
    pub operation: Option<String>,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep: Option<std::num::NonZeroUsize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub network_action: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lease: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ResponseType {
    Output,
    Error,
    Complete,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct Response {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: ResponseType,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub data: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
}

impl Response {
    pub fn output(id: impl Into<String>, data: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            kind: ResponseType::Output,
            data: data.into(),
            exit_code: None,
        }
    }

    pub fn error(id: impl Into<String>, data: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            kind: ResponseType::Error,
            data: data.into(),
            exit_code: None,
        }
    }

    pub fn complete(id: impl Into<String>, exit_code: i32) -> Self {
        Self {
            id: id.into(),
            kind: ResponseType::Complete,
            data: String::new(),
            exit_code: Some(exit_code),
        }
    }
}
