-- Run against both databases. Compare IDs and hashes without logging user content.
SELECT CONCAT('user|', Id, '|', MD5(CONCAT(Username, '|', Email)))
  FROM Users
UNION ALL
SELECT CONCAT('team|', Id, '|', MD5(CONCAT(Name, '|', DisplayName)))
  FROM Teams
UNION ALL
SELECT CONCAT('channel|', Id, '|', MD5(CONCAT(TeamId, '|', Type, '|', Name, '|', DisplayName)))
  FROM Channels
UNION ALL
SELECT CONCAT('member|', ChannelId, '|', MD5(UserId))
  FROM ChannelMembers
UNION ALL
SELECT CONCAT('post|', Id, '|', MD5(CONCAT(ChannelId, '|', UserId, '|', Message)))
  FROM Posts
UNION ALL
SELECT CONCAT('file|', Id, '|', MD5(CONCAT(PostId, '|', Path)))
  FROM FileInfo;
